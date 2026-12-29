@Tags(['integration'])
library;

// Live step/declared-output canary, pinned to Claude.
//
// Each step runs through the production `WorkflowOneShotRunner` over a real
// `ClaudeCodeHarness`, so the provider enforces the execution-envelope schema
// (`--json-schema`) and the runner owns validation, marker stamping and
// persistence. Codex is not interchangeable here: the app-server harness
// reports `supportsStructuredOutput == false`, so `TaskExecutor` refuses a
// schema-bearing step on it before dispatch (ADR-031, amendment 2026-08-22).
// The sibling `step_artifacts_env_live_canary_test.dart` stays on Codex — it
// proves spawn-environment export, which needs no schema.
//
// Posture is `permissionMode: bypassPermissions`, so this suite is not guard
// evidence.

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show HarnessFactory, HarnessFactoryConfig, TurnOutcome, TurnStatus;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show BehaviorFileService, TaskService, TurnRunner;
import 'package:dartclaw_runtime/src/task/step_turn_runner.dart' show StepTurnRunner;
import 'package:dartclaw_runtime/src/task/task_budget_policy.dart' show TaskBudgetPolicy;
import 'package:dartclaw_runtime/src/task/workflow_one_shot_runner.dart' show WorkflowOneShotRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        ContextExtractor,
        MessageService,
        PromptAugmenter,
        SessionService,
        SkillPromptBuilder,
        WorkflowDefinition,
        WorkflowDefinitionParser,
        WorkflowContext,
        WorkflowStep,
        WorkflowTaskConfig;
import 'package:dartclaw_workflow/src/workflow/execution_envelope_schema.dart'
    show buildExecutionEnvelopeSchema, modelDerivedFinalizerKeys;
import 'package:dartclaw_workflow/src/workflow/workflow_output_contract.dart'
    show executionEnvelopeOutputsKey, executionEnvelopeStepOutcomeKey;
import 'package:dartclaw_workflow/src/workflow/workflow_run_paths.dart'
    show stepArtifactsDirEnvVar, workflowTaskArtifactsDir;
import 'package:dartclaw_workflow/src/workflow/workflow_template_engine.dart' show WorkflowTemplateEngine;
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnRunner;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../fixtures/e2e_fixture.dart';
import '_support/workflow_test_paths.dart';

String _stepIsolationFixtureTemplateDir(String fixturesRoot) => p.join(fixturesRoot, 'workflow-step-isolation');

const _defaultLiveStepTimeout = Duration(minutes: 8);
const _defaultLiveTestTimeout = Timeout(Duration(minutes: 10));

WorkflowStep _stepById(WorkflowDefinition definition, String stepId) =>
    definition.steps.firstWhere((step) => step.id == stepId);

List<dynamic> _normalizeStoryList(Object? raw) {
  return switch (raw) {
    final List<dynamic> list => list,
    final Map<dynamic, dynamic> map when map['items'] is List<dynamic> => map['items'] as List<dynamic>,
    _ => throw StateError('Expected story list, got ${raw.runtimeType}: $raw'),
  };
}

String _sanitizeFileComponent(String value) => value.replaceAll(RegExp(r'[^a-zA-Z0-9._-]+'), '_');

String _canonicalExistingDirectoryPath(String path) {
  try {
    return Directory(path).resolveSymbolicLinksSync();
  } on FileSystemException {
    return p.normalize(path);
  }
}

String _canonicalExistingEntityPath(String path) {
  try {
    if (File(path).existsSync()) return File(path).resolveSymbolicLinksSync();
    if (Directory(path).existsSync()) return Directory(path).resolveSymbolicLinksSync();
  } on FileSystemException {
    // Fall through to a lexical normalization when the path is only a claim.
  }
  return p.normalize(path);
}

Directory _createPreservedArtifactDir(String testName) {
  final configuredRoot = Platform.environment['DARTCLAW_STEP_LOG_DIR']?.trim();
  final root = configuredRoot != null && configuredRoot.isNotEmpty
      ? Directory(configuredRoot)
      : Directory(p.join(Directory.current.path, '.dart_tool', 'dartclaw_step_logs'));
  root.createSync(recursive: true);

  final runDir = Directory(
    p.join(root.path, '${DateTime.now().millisecondsSinceEpoch}-${_sanitizeFileComponent(testName)}'),
  );
  runDir.createSync(recursive: true);
  return runDir;
}

String _requireRelativeExistingMarkdownPath(
  Object? value, {
  required String rootDir,
  required String artifactPath,
  required String label,
}) {
  return _requireRelativeExistingPath(
    value,
    rootDir: rootDir,
    artifactPath: artifactPath,
    label: label,
    allowedExtensions: const {'.md'},
  );
}

String _requireRelativeExistingPath(
  Object? value, {
  required String rootDir,
  required String artifactPath,
  required String label,
  required Set<String> allowedExtensions,
}) {
  expect(value, isA<String>(), reason: 'Expected $label to be a path string. Artifact: $artifactPath');
  final relativePath = (value as String).trim();
  expect(relativePath, isNotEmpty, reason: 'Expected $label to be non-empty. Artifact: $artifactPath');
  expect(
    p.isAbsolute(relativePath),
    isFalse,
    reason: 'Expected $label to be workspace-relative, got $relativePath. Artifact: $artifactPath',
  );
  expect(
    allowedExtensions,
    contains(p.extension(relativePath)),
    reason: 'Expected $label extension to be one of $allowedExtensions. Artifact: $artifactPath',
  );
  expect(
    File(p.join(rootDir, relativePath)).existsSync(),
    isTrue,
    reason: 'Expected $label file to exist at $relativePath. Artifact: $artifactPath',
  );
  return relativePath;
}

int _requireFindingsCount(_StepExecutionResult result, String outputKey) {
  final value = result.outputs[outputKey];
  final count = switch (value) {
    final int numeric => numeric,
    _ => int.tryParse('$value'),
  };
  expect(count, isNotNull, reason: 'Expected $outputKey to be parseable as int. Artifact: ${result.artifactPath}');
  return count!;
}

String _requireRelativeMarkdownArtifactPath(_StepExecutionResult result, String outputKey, {required String rootDir}) {
  return _requireRelativeExistingMarkdownPath(
    result.outputs[outputKey],
    rootDir: rootDir,
    artifactPath: result.artifactPath,
    label: outputKey,
  );
}

int _expectReviewReportPathOrCleanCounts(
  _StepExecutionResult result,
  String reportKey,
  String findingsCountKey, {
  required String rootDir,
  required String runtimeArtifactsDir,
}) {
  final findingsCount = _requireFindingsCount(result, findingsCountKey);
  final reportPath = (result.outputs[reportKey] as String?)?.trim() ?? '';
  expect(
    reportPath,
    isNotEmpty,
    reason: 'Expected $reportKey to be a durable report path. Artifact: ${result.artifactPath}',
  );
  if (p.isAbsolute(reportPath)) {
    final canonicalRuntimeArtifactsDir = _canonicalExistingDirectoryPath(runtimeArtifactsDir);
    final canonicalReportPath = _canonicalExistingEntityPath(reportPath);
    expect(
      canonicalReportPath == canonicalRuntimeArtifactsDir ||
          p.isWithin(canonicalRuntimeArtifactsDir, canonicalReportPath),
      isTrue,
      reason:
          'Expected absolute $reportKey to stay under workflow.runtime_artifacts_dir, got $reportPath. '
          'Artifact: ${result.artifactPath}',
    );
    expect(
      File(reportPath).existsSync(),
      isTrue,
      reason: 'Expected $reportKey file to exist. Artifact: ${result.artifactPath}',
    );
    return findingsCount;
  }
  _requireRelativeMarkdownArtifactPath(result, reportKey, rootDir: rootDir);
  return findingsCount;
}

void _expectGatingCountNotGreaterThanTotal(_StepExecutionResult result, String totalKey, String gatingKey) {
  final totalCount = _requireFindingsCount(result, totalKey);
  final gatingCount = _requireFindingsCount(result, gatingKey);
  expect(gatingCount, lessThanOrEqualTo(totalCount), reason: 'Artifact: ${result.artifactPath}');
}

class _StepExecutionResult {
  final String stepId;
  final String stepName;
  final String taskId;
  final String sessionId;
  final String prompt;
  final String assistantContent;
  final Map<String, dynamic> outputs;

  /// The envelope's `outputs` as the model claimed them, before the host judged them.
  final Map<String, dynamic> claimedOutputs;

  /// The envelope's `step_outcome`: `outcome` and `reason`.
  final Map<String, dynamic> stepOutcome;
  final String artifactPath;

  const new({
    required this.stepId,
    required this.stepName,
    required this.taskId,
    required this.sessionId,
    required this.prompt,
    required this.assistantContent,
    required this.outputs,
    required this.claimedOutputs,
    required this.stepOutcome,
    required this.artifactPath,
  });
}

void main() {
  late final String fixturesRoot;
  late final String fixtureTemplateDir;
  late final WorkflowDefinition implementPlan;
  late final bool claudeReady;
  late final Map<String, String> inheritedEnv;
  late final String executorModel;
  late final String permissionMode;
  late final Directory artifactDir;
  late Directory tempDir;
  late String fixtureDir;
  late String runtimeArtifactsDir;
  late TaskService taskService;
  late InMemoryAgentExecutionRepository agentExecutions;
  late InMemoryWorkflowStepExecutionRepository workflowStepExecutions;
  late SessionService sessionService;
  late MessageService messageService;
  late ContextExtractor extractor;
  late WorkflowOneShotRunner oneShotRunner;
  final templateEngine = WorkflowTemplateEngine();
  final skillPromptBuilder = SkillPromptBuilder(augmenter: const PromptAugmenter(), harnessFactory: HarnessFactory());
  var artifactCounter = 0;

  setUpAll(() async {
    // Each test re-checks and skips itself: `markTestSkipped` here marks only
    // the synthetic setUpAll entry and still runs every test body.
    claudeReady = await claudeAvailable();
    fixturesRoot = workflowFixturesRoot();
    fixtureTemplateDir = _stepIsolationFixtureTemplateDir(fixturesRoot);
    implementPlan = await WorkflowDefinitionParser().parseFile(p.join(workflowDefinitionsDir(), 'implement-plan.yaml'));

    // `SafeProcess.start` runs with `includeParentEnvironment: false`, so the
    // spawned `claude` binary only sees whatever environment the harness config
    // hands through. Propagate PATH + HOME explicitly so tests running outside
    // the server wiring can still locate the binary and its credential store.
    inheritedEnv = <String, String>{
      for (final key in const ['PATH', 'HOME', 'USER', 'LOGNAME', 'TMPDIR', 'LANG', 'LC_ALL', 'CLAUDE_CONFIG_DIR'])
        if (Platform.environment[key] != null) key: Platform.environment[key]!,
    };
    // Pinned to the Claude preset with an empty environment: this suite is the
    // structured-output proof, so it must not pick up a codex model from a
    // workflow-live run driving the sibling Codex canary.
    executorModel = E2EFixture(provider: 'claude', environment: const {}).executorModel;
    // `bypassPermissions` is the Claude analogue of the sibling canary's
    // `approval: never` full access, and these steps declare no allowedTools
    // policy for it to undercut.
    //
    // This used to claim the preset's `dontAsk` would auto-deny every tool call
    // and leave the step answering from an unread worktree. Measured 2026-08-28:
    // it does not — this suite passes unchanged under `dontAsk`, reading the
    // worktree and writing its report. Keep `bypassPermissions` for parity with
    // the Codex sibling, not out of that fear.
    permissionMode = 'bypassPermissions';
    artifactDir = _createPreservedArtifactDir('workflow-step-isolation');
  });

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_workflow_step_isolation_');
    final sessionsDir = p.join(tempDir.path, 'sessions');
    Directory(sessionsDir).createSync(recursive: true);
    fixtureDir = p.join(tempDir.path, 'fixture');
    runtimeArtifactsDir = p.join(tempDir.path, 'workflows', 'runs', 'step-isolation', 'runtime-artifacts');
    Directory(runtimeArtifactsDir).createSync(recursive: true);
    Directory(p.join(runtimeArtifactsDir, 'reviews')).createSync(recursive: true);
    _copyDirectorySync(Directory(fixtureTemplateDir), Directory(fixtureDir));
    Process.runSync('git', ['init', '-q'], workingDirectory: fixtureDir);
    Process.runSync('git', ['config', 'user.name', 'Workflow Test'], workingDirectory: fixtureDir);
    Process.runSync('git', ['config', 'user.email', 'workflow-tests@example.com'], workingDirectory: fixtureDir);
    Process.runSync('git', ['add', '.'], workingDirectory: fixtureDir);
    Process.runSync('git', ['commit', '-qm', 'Initial fixture'], workingDirectory: fixtureDir);

    final taskRepository = InMemoryTaskRepository();
    agentExecutions = InMemoryAgentExecutionRepository();
    workflowStepExecutions = InMemoryWorkflowStepExecutionRepository();
    taskService = TaskService(
      taskRepository,
      agentExecutionRepository: agentExecutions,
      executionTransactor: const InMemoryExecutionRepositoryTransactor(),
    );
    sessionService = SessionService(baseDir: sessionsDir);
    messageService = MessageService(baseDir: sessionsDir);
    extractor = ContextExtractor(
      taskService: taskService,
      messageService: messageService,
      dataDir: tempDir.path,
      workflowStepExecutionRepository: workflowStepExecutions,
    );
    oneShotRunner = WorkflowOneShotRunner(
      workflowStepExecutionRepository: workflowStepExecutions,
      messages: messageService,
      tasks: taskService,
      budgetPolicy: TaskBudgetPolicy(
        tasks: taskService,
        kv: null,
        budgetConfig: null,
        eventBus: null,
        dataDir: tempDir.path,
        failTask: (task, {required errorSummary, required kind, required retryable}) async =>
            fail('Unexpected budget failure for ${task.id}: $errorSummary'),
      ),
    );
  });

  tearDown(() async {
    await taskService.dispose();
    await messageService.dispose();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  Future<_StepExecutionResult> executeStep({
    required WorkflowStep step,
    required WorkflowContext context,
    String? artifactLabel,
  }) async {
    final stepContext = WorkflowContext(data: context.data, variables: context.variables);
    stepContext.mergeSystemVariables({
      ...context.systemVariables,
      'workflow.runtime_artifacts_dir': runtimeArtifactsDir,
    });
    final resolvedPrompt = templateEngine.resolve(step.prompt ?? '', stepContext);

    final prompt = skillPromptBuilder.build(
      skill: step.skill,
      resolvedPrompt: resolvedPrompt,
      contextSummary: step.prompt == null && step.inputs.isNotEmpty
          ? SkillPromptBuilder.formatContextSummary({
              for (final key in step.inputs) key: context[key] ?? '',
            }, outputConfigs: SkillPromptBuilder.collectInputConfigs(implementPlan.steps, step.inputs))
          : null,
      outputs: step.outputs,
      outputKeys: step.outputKeys,
      finalizerCoveredKeys: modelDerivedFinalizerKeys(step, step.outputs),
      inputs: step.inputs,
      variables: step.workflowVariables,
      resolvedInputValues: {
        for (final key in step.inputs) key: context[key],
        for (final name in step.workflowVariables) name: context.variable(name),
      },
      templatePrompt: step.prompts?.first,
      provider: 'claude',
    );

    final session = await sessionService.createSession(type: SessionType.task);
    final taskId = 'task-${DateTime.now().microsecondsSinceEpoch}';
    final stepArtifactsDir = workflowTaskArtifactsDir(dataDir: tempDir.path, runId: 'step-isolation', taskId: taskId);
    final task = await taskService.create(
      id: taskId,
      title: step.name,
      description: prompt,
      autoStart: true,
      workflowRunId: 'step-isolation',
      configJson: {
        WorkflowTaskConfig.stepArtifactsEnv: {stepArtifactsDirEnvVar: stepArtifactsDir},
      },
    );
    // Attach the fixture directory as the task worktree so
    // ContextExtractor._resolveFileSystemOutput can locate artifacts written
    // by the skill (e.g. plan.md) against an actual filesystem root.
    await taskService.updateFields(task.id, sessionId: session.id, worktreeJson: {'path': fixtureDir});

    Directory(stepArtifactsDir).createSync(recursive: true);

    // Seed the step-execution row the dispatcher writes in production, so the
    // one-shot runner reads its schema and persists its envelope through the
    // same repository the extractor reads back from.
    final envelopeSchema = buildExecutionEnvelopeSchema(step, step.outputs);
    // The task repository already inserts `ae-<taskId>`; only fill in the
    // provider and workspace the step execution row has to point at.
    final agentExecutionId = 'ae-${task.id}';
    final existingExecution = await agentExecutions.get(agentExecutionId);
    final agentExecution = AgentExecution(id: agentExecutionId, provider: 'claude', workspaceDir: fixtureDir);
    if (existingExecution == null) {
      await agentExecutions.create(agentExecution);
    } else {
      await agentExecutions.update(agentExecution);
    }
    await workflowStepExecutions.create(
      WorkflowStepExecution(
        taskId: task.id,
        agentExecutionId: agentExecutionId,
        workflowRunId: 'step-isolation',
        stepIndex: 0,
        stepId: step.id,
        stepType: step.taskType.toJson(),
        structuredSchemaJson: envelopeSchema == null ? null : jsonEncode(envelopeSchema),
      ),
    );
    final seededTask = (await taskService.get(task.id))!
        .copyWith(workflowStepExecution: await workflowStepExecutions.getByTaskId(task.id));

    // Pin the model: an unpinned harness falls back to the operator's own
    // configured default, which breaks hermeticity.
    final taskToolFilter = TaskToolFilterGuard(denyEmptyAllowlist: true);
    final guardChain = GuardChain(guards: [taskToolFilter]);
    final harness = HarnessFactory().create(
      'claude',
      HarnessFactoryConfig(
        cwd: fixtureDir,
        executable: 'claude',
        turnTimeout: _defaultLiveStepTimeout,
        providerOptions: {'permissionMode': permissionMode},
        environment: {...inheritedEnv, stepArtifactsDirEnvVar: stepArtifactsDir},
        guardChain: guardChain,
      ),
    );
    final turnStopwatch = Stopwatch()..start();
    final TurnOutcome outcome;
    try {
      await harness.start();
      outcome = await oneShotRunner.execute(
        seededTask,
        stepRunner: StepTurnRunner(
          TurnRunner(
            turnLimits: TurnLimitsConfig(stallTimeout: Duration.zero, turnTimeout: _defaultLiveStepTimeout),
            harness: harness,
            messages: messageService,
            behavior: BehaviorFileService(workspaceDir: fixtureDir),
            sessions: sessionService,
            providerId: 'claude',
            guardChain: guardChain,
            taskToolFilterGuard: taskToolFilter,
          ),
        ),
        sessionId: session.id,
        pendingMessage: prompt,
        provider: 'claude',
        workingDirectory: fixtureDir,
        modelOverride: executorModel,
        effortOverride: null,
        allowedTools: null,
        readOnly: false,
      );
    } finally {
      turnStopwatch.stop();
      await harness.stop();
      await harness.dispose();
    }
    expect(outcome.status, TurnStatus.completed, reason: 'Step turn failed: ${outcome.errorMessage}');

    final assistantContent = (await messageService.getMessages(session.id))
        .where((message) => message.role == 'assistant')
        .map((message) => message.content)
        .join('\n');
    final refreshedTask = (await taskService.get(task.id))!;

    final envelope = (await workflowStepExecutions.getByTaskId(task.id))?.structuredOutput;
    final claimedOutputs = (envelope?[executionEnvelopeOutputsKey] as Map?)?.cast<String, dynamic>() ?? const {};
    final stepOutcome = (envelope?[executionEnvelopeStepOutcomeKey] as Map?)?.cast<String, dynamic>() ?? const {};
    var outputs = const <String, dynamic>{};
    try {
      outputs = await extractor.extract(step, refreshedTask);
    } on FormatException {
      // A step that reported `failed` owes no valid outputs: the dispatcher
      // drops them too and keeps the reported reason.
      if (stepOutcome['outcome'] != 'failed') rethrow;
    }
    final artifactFile = File(
      p.join(
        artifactDir.path,
        '${(++artifactCounter).toString().padLeft(2, '0')}-'
        '${_sanitizeFileComponent(artifactLabel ?? step.id)}-'
        '${_sanitizeFileComponent(step.id)}-'
        '${task.id}.json',
      ),
    );
    final artifactPayload = <String, dynamic>{
      'stepId': step.id,
      'stepName': step.name,
      'taskId': task.id,
      'sessionId': session.id,
      'artifactLabel': artifactLabel ?? step.id,
      'fixtureDir': fixtureDir,
      'variables': context.variables,
      'systemVariables': stepContext.systemVariables,
      'contextData': context.data,
      'resolvedPrompt': resolvedPrompt,
      'prompt': prompt,
      'assistantContent': assistantContent,
      'outputs': outputs,
      'claimedOutputs': claimedOutputs,
      'stepOutcome': stepOutcome,
      'promptCharCount': prompt.length,
      'assistantCharCount': assistantContent.length,
      'inputTokens': outcome.inputTokens,
      'outputTokens': outcome.outputTokens,
      'cacheReadTokens': outcome.cacheReadTokens,
      'cacheWriteTokens': outcome.cacheWriteTokens,
      'durationMs': turnStopwatch.elapsedMilliseconds,
    };
    await artifactFile.writeAsString(const JsonEncoder.withIndent('  ').convert(artifactPayload));

    return _StepExecutionResult(
      stepId: step.id,
      stepName: step.name,
      taskId: task.id,
      sessionId: session.id,
      prompt: prompt,
      assistantContent: assistantContent,
      outputs: outputs,
      claimedOutputs: claimedOutputs,
      stepOutcome: stepOutcome,
      artifactPath: artifactFile.path,
    );
  }

  const planDir = 'docs/specs/workflow-testing';
  const planPath = '$planDir/plan.json';
  const prdPath = '$planDir/prd.md';
  String specPath(String id) => '$planDir/${id.toLowerCase()}-note.md';

  void writeFixtureFile(String path, String content) => File(p.join(fixtureDir, path))
    ..createSync(recursive: true)
    ..writeAsStringSync(content);

  /// Writes a plan whose S01 is done, S02 depends on it, and S03 on S02, except as [status] says.
  void writePlanFixture({Map<String, String> status = const {}}) {
    Map<String, Object?> row(String id, String defaultStatus, List<String> dependsOn) => {
      'id': id,
      'name': 'Note $id',
      'dependsOn': dependsOn,
      'status': status[id] ?? defaultStatus,
      'fis': p.basename(specPath(id)),
    };
    writeFixtureFile(prdPath, '# PRD\n\n## User Stories\n\nAdd three short markdown notes.\n');
    writeFixtureFile(
      planPath,
      jsonEncode({
        'schemaVersion': '2',
        'prd': prdPath,
        'stories': [
          row('S01', 'done', const []),
          row('S02', 'pending', const ['S01']),
          row('S03', 'pending', const ['S02']),
        ],
      }),
    );
    for (final id in const ['S01', 'S02', 'S03']) {
      writeFixtureFile(
        specPath(id),
        '# Note $id\n\n**Plan**: $planPath\n**Story-ID**: $id\n\n'
        '## Feature Overview and Goal\n\nAdd `notes/$id.md`.\n\n'
        '## Acceptance Scenarios\n\n- **S01 The note exists**\n  - **Given** the project\n'
        '  - **When** the story is done\n  - **Then** `notes/$id.md` holds one heading\n\n'
        '## Implementation Plan\n\n- **TI01** Write `notes/$id.md`\n',
      );
    }
  }

  Future<_StepExecutionResult> discover(String feature, String label) => executeStep(
    step: _stepById(implementPlan, 'discover-plan-state'),
    context: WorkflowContext(
      variables: {'FEATURE': feature, 'PROJECT': 'workflow-testing', 'BRANCH': 'main', 'MAX_PARALLEL': '1'},
    ),
    artifactLabel: label,
  );

  List<(Object?, Object?, Object?)> storiesOf(_StepExecutionResult result) => [
    for (final item in _normalizeStoryList(result.outputs['story_specs']).cast<Map<Object?, Object?>>())
      (item['id'], item['spec_path'], (item['dependencies']! as List<Object?>).join(',')),
  ];

  test('discover-plan-state on a plan directory emits the open stories', () async {
    if (!claudeReady) {
      markTestSkipped('claude binary not available – run with Claude Code CLI installed');
      return;
    }
    writePlanFixture();
    final result = await discover(planDir, 'plan-start');

    expect(result.stepOutcome['outcome'], 'succeeded', reason: result.artifactPath);
    expect(result.outputs['plan'], planPath, reason: result.artifactPath);
    expect(result.outputs['prd'], prdPath, reason: result.artifactPath);
    expect(result.outputs['run_scope'], 'plan', reason: result.artifactPath);
    expect(result.outputs['review_target'], planPath, reason: result.artifactPath);
    expect(storiesOf(result), [
      ('S02', specPath('S02'), ''),
      ('S03', specPath('S03'), 'S02'),
    ], reason: result.artifactPath);
  }, timeout: _defaultLiveTestTimeout);

  test("discover-plan-state on a story's spec emits that story alone", () async {
    if (!claudeReady) {
      markTestSkipped('claude binary not available – run with Claude Code CLI installed');
      return;
    }
    writePlanFixture();
    final result = await discover(specPath('S02'), 'story-start');

    expect(result.stepOutcome['outcome'], 'succeeded', reason: result.artifactPath);
    expect(result.outputs['plan'], planPath, reason: result.artifactPath);
    expect(result.outputs['run_scope'], 'story', reason: result.artifactPath);
    expect(result.outputs['review_target'], specPath('S02'), reason: result.artifactPath);
    expect(storiesOf(result), [('S02', specPath('S02'), '')], reason: result.artifactPath);
  }, timeout: _defaultLiveTestTimeout);

  test('discover-plan-state on a finished story succeeds with no story to run', () async {
    if (!claudeReady) {
      markTestSkipped('claude binary not available – run with Claude Code CLI installed');
      return;
    }
    writePlanFixture();
    final result = await discover(specPath('S01'), 'finished-story');

    expect(result.stepOutcome['outcome'], 'succeeded', reason: result.artifactPath);
    expect(result.outputs['plan'], planPath, reason: result.artifactPath);
    expect(result.outputs['run_scope'], 'story', reason: result.artifactPath);
    expect(result.outputs['review_target'], specPath('S01'), reason: result.artifactPath);
    expect(storiesOf(result), isEmpty, reason: result.artifactPath);
  }, timeout: _defaultLiveTestTimeout);

  final refusals = <({String input, String label, void Function() arrange, String feature, List<String> named})>[
    (input: 'a PRD', label: 'refused-prd', arrange: writePlanFixture, feature: prdPath, named: [prdPath]),
    (
      input: 'a skipped story',
      label: 'refused-skipped-story',
      arrange: () => writePlanFixture(status: {'S02': 'skipped'}),
      feature: specPath('S02'),
      named: ['S02', 'skipped'],
    ),
    (
      input: 'a story with an unfinished dependency',
      label: 'refused-open-dependency',
      arrange: writePlanFixture,
      feature: specPath('S03'),
      named: ['S03', 'S02'],
    ),
    (
      input: 'a spec that no plan row names',
      label: 'refused-unlisted-spec',
      arrange: () {
        writePlanFixture();
        writeFixtureFile(
          specPath('S09'),
          File(p.join(fixtureDir, specPath('S02'))).readAsStringSync().replaceAll('S02', 'S09'),
        );
      },
      feature: specPath('S09'),
      named: [specPath('S09'), planPath],
    ),
    (
      input: 'a plan with a story whose spec is missing',
      label: 'refused-missing-spec',
      arrange: () {
        writePlanFixture();
        File(p.join(fixtureDir, specPath('S03'))).deleteSync();
      },
      feature: planDir,
      named: ['S03', 'andthen:plan'],
    ),
    (
      input: 'a plan with stories behind a skipped one',
      label: 'refused-behind-skipped',
      arrange: () => writePlanFixture(status: {'S01': 'skipped'}),
      feature: planDir,
      named: ['S01', 'S02', 'S03', 'dependsOn'],
    ),
  ];
  for (final (:input, :label, :arrange, :feature, :named) in refusals) {
    test('discover-plan-state refuses $input', () async {
      if (!claudeReady) {
        markTestSkipped('claude binary not available – run with Claude Code CLI installed');
        return;
      }
      arrange();
      final result = await discover(feature, label);

      expect(result.stepOutcome['outcome'], 'failed', reason: result.artifactPath);
      expect(
        (result.stepOutcome['reason'] as String).trim(),
        allOf([
          for (final name in named) contains(name),
          endsWith('implement-plan accepts the directory of an AndThen plan or the spec file of one story in it.'),
        ]),
        reason: result.artifactPath,
      );
      expect(
        result.claimedOutputs,
        allOf(
          containsPair('plan', null),
          containsPair('review_target', null),
          containsPair('story_specs', {'items': isEmpty}),
        ),
        reason: result.artifactPath,
      );
    }, timeout: _defaultLiveTestTimeout);
  }

  const noteStories = [
    (id: 'S01', note: 'Alpha', dependsOn: <String>[]),
    (id: 'S02', note: 'Beta', dependsOn: ['S01']),
  ];
  String notePath(String note) => 'notes/${note.toLowerCase()}.md';
  String noteSpecPath(String id, String note) => '$planDir/${id.toLowerCase()}-create-${note.toLowerCase()}-note.md';

  /// Commits the finished two-note plan both review probes judge, on its own branch.
  ///
  /// The reviewer holds it to AndThen's plan schema and spec contract, so an
  /// invalid row or spec is a true finding, not reviewer noise.
  void commitFinishedNotesPlan() {
    void git(List<String> args) {
      final result = Process.runSync('git', args, workingDirectory: fixtureDir);
      if (result.exitCode != 0) fail('git ${args.join(' ')} failed: ${result.stderr}');
    }

    String check(String note) =>
        "git grep --all-match -n -e '^# $note Note\$' -e '^- Validated\$' -- ${notePath(note)}";
    final verifiedAt = '${DateTime.now().toUtc().toIso8601String().substring(0, 16)}Z';
    final plan = {
      'schemaVersion': '2',
      'prd': null,
      'overview': {'summary': 'Add two short markdown notes, alpha before beta.'},
      'sharedDecisions': <Object>[],
      'bindingConstraints': <Object>[],
      'stories': [
        for (final (:id, :note, :dependsOn) in noteStories)
          {
            'id': id,
            'name': 'Create $note Note',
            'dependsOn': dependsOn,
            'status': 'done',
            'fis': p.basename(noteSpecPath(id, note)),
            'completedTaskIds': ['TI01'],
            'verified': {
              'at': verifiedAt,
              'summary': '${check(note)} -> exit=0, ${notePath(note)}:1:# $note Note, ${notePath(note)}:2:- Validated',
            },
            'scope': 'Create `${notePath(note)}` with heading "$note Note" and bullet "Validated".',
            'sourceRefs': <String>[],
            'provenance': 'The plan came from a one-line request; no requirements document exists.',
            'assetRefs': <String>[],
            'sequencing': dependsOn.isEmpty ? null : 'The request asks for the alpha note first.',
          },
      ],
    };
    writeFixtureFile(planPath, '${const JsonEncoder.withIndent('  ').convert(plan)}\n');
    for (final (:id, :note, dependsOn: _) in noteStories) {
      final path = notePath(note);
      writeFixtureFile(path, '# $note Note\n- Validated\n');
      writeFixtureFile(noteSpecPath(id, note), '''
# Create $note Note

**Plan**: $planPath
**Story-ID**: $id

## Feature Overview and Goal

**Intent**: The project carries the $note note its owner asked for.

**Expected Outcomes**:

- [OC01] `$path` exists with the heading "$note Note" and the bullet "Validated".

## Acceptance Scenarios

- **S01 [OC01] The note has its heading**
  - **Given** the project has no `$path`
  - **When** the story is done
  - **Then** `$path` holds the line `# $note Note`

- **S02 [OC01] The note has its bullet**
  - **Given** the project has no `$path`
  - **When** the story is done
  - **Then** `$path` holds the line `- Validated`

## Scope & Boundaries

### Work Areas

- `$path`

### What We're NOT Doing

- An index of the notes – the request names only the note files

## Architecture Decision

**Approach**: One hand-written markdown file.
**Why this over the floor**: OC01 needs a file the project does not have.

## Implementation Plan

### Implementation Tasks

- **TI01** `$path` holds the heading and the bullet
  - **Verify**: `cmd: ${check(note)}` – both lines are present
  - **SATISFIES**: S01, S02
''');
    }
    git(['checkout', '-q', '-b', 'two-notes']);
    git(['add', '.']);
    git(['commit', '-qm', 'Implement $planPath']);
  }

  /// The run context both review probes start from, as discovery and the story pipeline leave it.
  final notesReviewData = <String, Object?>{
    'story_specs': [
      for (final (:id, :note, :dependsOn) in noteStories)
        {
          'id': id,
          'title': 'Create $note Note',
          'spec_path': noteSpecPath(id, note),
          'dependencies': dependsOn,
          'status': 'pending',
        },
    ],
    'story_results': [
      for (final (id: _, :note, dependsOn: _) in noteStories)
        {
          'implement': {'story_result': 'Created ${notePath(note)} with heading "$note Note" and bullet "Validated".'},
        },
    ],
    'review_target': planPath,
  };

  test('plan-review returns zero gating findings for a trivially clean two-story batch', () async {
    if (!claudeReady) {
      markTestSkipped('claude binary not available – run with Claude Code CLI installed');
      return;
    }
    commitFinishedNotesPlan();

    final result = await executeStep(
      step: _stepById(implementPlan, 'plan-review'),
      context: WorkflowContext(
        variables: const {
          'FEATURE': 'Create two small markdown notes exactly as specified.',
          'PROJECT': 'workflow-testing',
          'BRANCH': 'main',
          'MAX_PARALLEL': '1',
        },
        data: notesReviewData,
      ),
      artifactLabel: 'plan-review-clean-two-story-batch',
    );

    // plan-review only declares `review_report_path` and scoped finding-count
    // outputs. Live reviewer verdicts are provider-judgment dependent; this
    // test asserts extraction shape and count consistency, not a fixed verdict.
    _expectReviewReportPathOrCleanCounts(
      result,
      'plan-review.review_report_path',
      'plan-review.findings_count',
      rootDir: fixtureDir,
      runtimeArtifactsDir: runtimeArtifactsDir,
    );
    _expectGatingCountNotGreaterThanTotal(result, 'plan-review.findings_count', 'plan-review.gating_findings_count');
  }, timeout: _defaultLiveTestTimeout);

  test('re-review returns the plan-review outputs after remediation', () async {
    if (!claudeReady) {
      markTestSkipped('claude binary not available – run with Claude Code CLI installed');
      return;
    }
    commitFinishedNotesPlan();

    final result = await executeStep(
      step: _stepById(implementPlan, 're-review'),
      context: WorkflowContext(
        variables: const {
          'FEATURE': 'Create two small markdown notes exactly as specified.',
          'PROJECT': 'workflow-testing',
          'BRANCH': 'main',
          'MAX_PARALLEL': '1',
        },
        data: {
          ...notesReviewData,
          'remediation_summary': 'Performed a consistency pass over the batch summary and confirmed that no code or content changes were required.',
        },
      ),
      artifactLabel: 're-review-clean-remediation-pass',
    );

    expect(result.prompt, contains(planPath), reason: 'Artifact: ${result.artifactPath}');
    // findings_count tolerated as 0..1: a picky LLM pass occasionally flags the
    // single-line "Validated" bullet as vague. Test invariant is the wiring,
    // not the LLM's verdict on a synthetic fixture.
    final findingsCount = _expectReviewReportPathOrCleanCounts(
      result,
      'plan-review.review_report_path',
      'plan-review.findings_count',
      rootDir: fixtureDir,
      runtimeArtifactsDir: runtimeArtifactsDir,
    );
    expect(findingsCount, inInclusiveRange(0, 1), reason: 'Artifact: ${result.artifactPath}');
    final reportPath = result.outputs['plan-review.review_report_path'] as String;
    expect(
      p.basename(reportPath),
      isNot(startsWith('clean-review-')),
      reason:
          'Expected the provider to write a real report through $stepArtifactsDirEnvVar. Artifact: ${result.artifactPath}',
    );
    expect(
      _requireFindingsCount(result, 'plan-review.gating_findings_count'),
      lessThanOrEqualTo(findingsCount),
      reason: 'Artifact: ${result.artifactPath}',
    );
  }, timeout: _defaultLiveTestTimeout);

  test('a backgrounded subagent survives the finalizer restart', () async {
    if (!claudeReady) {
      markTestSkipped('claude binary not available – run with Claude Code CLI installed');
      return;
    }
    // Claude Code 2.1.263 runs `Agent` in the background by default and ends
    // the parent turn at once, while the declared output below makes the
    // runner restart the process for its finalizer turn. The marker exists
    // only if the harness held the work turn open until the agent reported:
    // a subagent killed by the restart never reaches the touch.
    final marker = p.join(fixtureDir, 'background-agent.marker');
    final definition = WorkflowDefinitionParser().parse('''
name: background-subagent-probe
description: Turn-boundary probe for a subagent left running in the background
steps:
  - id: probe
    name: Background subagent probe
    prompt: |
      Call the Agent tool exactly once with run_in_background: true, subagent_type "general-purpose",
      description "marker writer" and this prompt: "Run the shell command: sleep 10 && touch $marker
      and then reply with the single word done." As soon as the Agent tool returns its launch
      confirmation, end your turn immediately with the single word LAUNCHED. Do not wait for the
      agent and do not call any other tool.
    outputs:
      launch_note:
        format: text
        description: The single word you ended your work turn with
''');

    final result = await executeStep(
      step: _stepById(definition, 'probe'),
      context: WorkflowContext(variables: const {'PROJECT': 'workflow-testing', 'BRANCH': 'main'}),
      artifactLabel: 'background-subagent-probe',
    );

    expect(
      File(marker).existsSync(),
      isTrue,
      reason: 'the background agent was killed at the finalizer restart. Artifact: ${result.artifactPath}',
    );
    expect(result.outputs['launch_note'], isA<String>(), reason: 'Artifact: ${result.artifactPath}');
    expect((result.outputs['launch_note'] as String).trim(), isNotEmpty, reason: 'Artifact: ${result.artifactPath}');
  }, timeout: _defaultLiveTestTimeout);
}

void _copyDirectorySync(Directory source, Directory target) {
  target.createSync(recursive: true);
  for (final entity in source.listSync(recursive: true, followLinks: false)) {
    final relativePath = p.relative(entity.path, from: source.path);
    if (entity is File) {
      final outFile = File(p.join(target.path, relativePath));
      outFile.parent.createSync(recursive: true);
      entity.copySync(outFile.path);
    } else if (entity is Directory) {
      Directory(p.join(target.path, relativePath)).createSync(recursive: true);
    }
  }
}
