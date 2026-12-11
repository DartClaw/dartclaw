import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_runtime/dartclaw_runtime.dart' show TaskService;
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show
        InMemoryAgentExecutionRepository,
        InMemoryExecutionRepositoryTransactor,
        InMemoryTaskRepository,
        InMemoryWorkflowStepExecutionRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        ArtifactKind,
        ContextExtractor,
        MessageService,
        OutputConfig,
        OutputFormat,
        SessionService,
        Task,
        executionEnvelopeMarkerKey,
        executionEnvelopeOutputsKey,
        executionEnvelopeVersion,
        WorkflowStep,
        WorkflowTaskConfig,
        WorkflowTaskType;
import 'package:dartclaw_workflow/src/workflow/workflow_run_paths.dart' show stepArtifactsDirEnvVar;
import 'package:path/path.dart' as p;

typedef ReviewProducer = ({String name, String stepId, String? summaryKey, String totalKey, String gatingKey});

const reviewSummaryProducers = <ReviewProducer>[
  (
    name: 'dartclaw-review',
    stepId: 'review-code',
    summaryKey: 'review_summary',
    totalKey: 'review-code.findings_count',
    gatingKey: 'review-code.gating_findings_count',
  ),
  (
    name: 'dartclaw-quick-review',
    stepId: 're-review',
    summaryKey: 'review_report_path',
    totalKey: 're-review.findings_count',
    gatingKey: 're-review.gating_findings_count',
  ),
  (
    name: 'dartclaw-architecture',
    stepId: 'architecture-review',
    summaryKey: null,
    totalKey: 'architecture-review.findings_count',
    gatingKey: 'architecture-review.gating_findings_count',
  ),
];

final class ContextExtractorTestHarness {
  late Directory tempDir;
  late String sessionsDir;
  late TaskService taskService;
  late InMemoryAgentExecutionRepository agentExecutions;
  late InMemoryWorkflowStepExecutionRepository workflowStepExecutions;
  late MessageService messageService;
  late SessionService sessionService;
  late ContextExtractor extractor;

  Future<void> setUp() async {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_ctx_extractor_test_');
    sessionsDir = p.join(tempDir.path, 'sessions');
    Directory(sessionsDir).createSync(recursive: true);

    agentExecutions = InMemoryAgentExecutionRepository();
    taskService = TaskService(
      InMemoryTaskRepository(),
      agentExecutionRepository: agentExecutions,
      executionTransactor: const InMemoryExecutionRepositoryTransactor(),
    );
    workflowStepExecutions = InMemoryWorkflowStepExecutionRepository();
    sessionService = SessionService(baseDir: sessionsDir);
    messageService = MessageService(baseDir: sessionsDir);
    extractor = ContextExtractor(
      taskService: taskService,
      messageService: messageService,
      dataDir: tempDir.path,
      workflowStepExecutionRepository: workflowStepExecutions,
    );
  }

  Future<void> tearDown() async {
    await taskService.dispose();
    await messageService.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  }

  Future<Task> createTask() async {
    return taskService.create(id: 'task-1', title: 'Test task', description: 'Test', autoStart: true);
  }

  Future<Task> buildTask(
    String id, {
    String? sessionId,
    String? projectId,
    String? workflowRunId,
    String? worktreePath,
    String? workflowWorkspaceDir,
    String? stepArtifactsDataDir,
  }) async {
    final agentExecutionId = workflowWorkspaceDir == null ? null : 'ae-workspace-$id';
    if (agentExecutionId != null) {
      await agentExecutions.create(AgentExecution(id: agentExecutionId, workspaceDir: workflowWorkspaceDir));
    }
    await taskService.create(
      id: id,
      title: 'Test',
      description: 'Test',
      autoStart: true,
      sessionId: sessionId,
      agentExecutionId: agentExecutionId,
      projectId: projectId,
      workflowRunId: workflowRunId,
      configJson: _stepArtifactsConfig(workflowRunId, id, dataDir: stepArtifactsDataDir),
    );
    if (worktreePath != null) {
      await taskService.updateFields(id, worktreeJson: {'path': worktreePath});
    }
    return (await taskService.get(id))!;
  }

  Future<Task> buildTaskWithWorktreeSource(String id, {String? branch, String? path}) async {
    final task = await buildTask(id);
    if (branch != null || path != null) {
      final worktreeJson = <String, dynamic>{'createdAt': '2026-01-01T00:00:00.000Z'};
      if (branch != null) worktreeJson['branch'] = branch;
      if (path != null) worktreeJson['path'] = path;
      await taskService.updateFields(task.id, worktreeJson: worktreeJson);
      return (await taskService.get(task.id))!;
    }
    return task;
  }

  WorkflowStep makeStep({String id = 'step1', Map<String, OutputConfig>? outputs}) {
    return WorkflowStep(id: id, name: 'Step 1', prompts: ['Do something'], outputs: outputs);
  }

  WorkflowStep worktreeSourceStep(String outputKey, String source) {
    return WorkflowStep(
      id: 'coding-step',
      name: 'Fix',
      taskType: WorkflowTaskType.agent,
      prompts: const ['Fix the bug'],
      outputs: {outputKey: OutputConfig(source: source)},
    );
  }

  WorkflowStep pathOutputStep(String key, {String id = 'step1'}) {
    // The canonical review-report key declares the `review_report_path` preset,
    // whose resolver narrows the step-dir capture to markdown. Other path keys
    // stay bare and fall back to the uniform `**/*` glob. Resolution itself is
    // identical for both — no output key or preset name selects a code path.
    return makeStep(
      id: id,
      outputs: {
        key: key == 'review_report_path'
            ? const OutputConfig(format: OutputFormat.path, schema: 'review_report_path')
            : const OutputConfig(format: OutputFormat.path),
      },
    );
  }

  Map<String, OutputConfig> reviewOutputs(String stepId, {String pathKey = 'review_report_path'}) => {
    pathKey: const OutputConfig(format: OutputFormat.path, schema: 'review_report_path'),
    '$stepId.findings_count': const OutputConfig(format: OutputFormat.json, schema: 'non_negative_integer'),
    '$stepId.gating_findings_count': const OutputConfig(format: OutputFormat.json, schema: 'non_negative_integer'),
  };

  Map<String, OutputConfig> reviewCountOutputs(ReviewProducer producer, {bool includeSummary = false}) {
    final outputs = <String, OutputConfig>{
      producer.totalKey: const OutputConfig(format: OutputFormat.json, schema: 'non_negative_integer'),
      producer.gatingKey: const OutputConfig(format: OutputFormat.json, schema: 'non_negative_integer'),
    };
    if (includeSummary && producer.summaryKey != null) {
      outputs[producer.summaryKey!] = const OutputConfig(format: OutputFormat.json, schema: 'verdict');
    }
    return outputs;
  }

  /// An extractor rooted at [dataDir] (defaults to the harness temp dir), for
  /// tests that need a data dir other than the shared one.
  ContextExtractor extractorFor({String? dataDir}) {
    return ContextExtractor(
      taskService: taskService,
      messageService: messageService,
      dataDir: dataDir ?? tempDir.path,
      workflowStepExecutionRepository: workflowStepExecutions,
    );
  }

  /// Seeds [context] as the declared outputs of the task's persisted execution
  /// envelope — the one channel extraction reads — while still leaving
  /// `$prefix$suffix` in the transcript, so a test can prove prose is inert.
  Future<Task> buildTaskWithContext(
    String taskId,
    Map<String, Object?> context, {
    String prefix = 'Done.',
    String suffix = '',
    String? projectId,
    String? workflowRunId,
    String? worktreePath,
    String? workflowWorkspaceDir,
    String? stepArtifactsDataDir,
  }) async {
    final session = await sessionService.getOrCreateMainSession();
    await messageService.insertMessage(sessionId: session.id, role: 'assistant', content: '$prefix$suffix');
    final task = await buildTask(
      taskId,
      sessionId: session.id,
      projectId: projectId,
      workflowRunId: workflowRunId,
      worktreePath: worktreePath,
      workflowWorkspaceDir: workflowWorkspaceDir,
      stepArtifactsDataDir: stepArtifactsDataDir,
    );
    await seedEnvelopeOutputs(taskId, context, workflowRunId: workflowRunId);
    return task;
  }

  /// Persists the execution envelope a finalizer turn would have written for
  /// [taskId], carrying [outputs] as its declared outputs.
  Future<void> seedEnvelopeOutputs(String taskId, Map<String, Object?> outputs, {String? workflowRunId}) async {
    final structuredOutputJson = jsonEncode({
      executionEnvelopeOutputsKey: outputs,
      executionEnvelopeMarkerKey: executionEnvelopeVersion,
    });
    final existing = await workflowStepExecutions.getByTaskId(taskId);
    if (existing != null) {
      await workflowStepExecutions.update(existing.copyWith(structuredOutputJson: structuredOutputJson));
      return;
    }
    final agentExecutionId = 'ae-ctx-$taskId';
    await agentExecutions.create(AgentExecution(id: agentExecutionId));
    await workflowStepExecutions.create(
      WorkflowStepExecution(
        taskId: taskId,
        agentExecutionId: agentExecutionId,
        workflowRunId: workflowRunId ?? 'wf-$taskId',
        stepIndex: 0,
        stepId: 'step1',
        structuredOutputJson: structuredOutputJson,
      ),
    );
  }

  Future<Map<String, dynamic>> extractStepFromContext(
    ContextExtractor extractor,
    WorkflowStep step,
    String taskId,
    Map<String, Object?> context, {
    String prefix = 'Done.',
    String suffix = '\n<step-outcome>{"status":"passed"}</step-outcome>',
    String? projectId,
    String? workflowRunId,
    String? worktreePath,
    String? workflowWorkspaceDir,
    String? stepArtifactsDataDir,
  }) async {
    final task = await buildTaskWithContext(
      taskId,
      context,
      prefix: prefix,
      suffix: suffix,
      projectId: projectId,
      workflowRunId: workflowRunId,
      worktreePath: worktreePath,
      workflowWorkspaceDir: workflowWorkspaceDir,
      stepArtifactsDataDir: stepArtifactsDataDir,
    );
    return extractor.extract(step, task);
  }

  Future<Map<String, dynamic>> extractPathOutputFromContext(
    ContextExtractor extractor,
    String outputKey,
    String taskId,
    Map<String, Object?> context, {
    String stepId = 'step1',
    String prefix = 'Done.',
    String suffix = '\n<step-outcome>{"status":"passed"}</step-outcome>',
    String? projectId,
    String? workflowRunId,
    String? worktreePath,
    String? workflowWorkspaceDir,
  }) {
    return extractStepFromContext(
      extractor,
      pathOutputStep(outputKey, id: stepId),
      taskId,
      context,
      prefix: prefix,
      suffix: suffix,
      projectId: projectId,
      workflowRunId: workflowRunId,
      worktreePath: worktreePath,
      workflowWorkspaceDir: workflowWorkspaceDir,
    );
  }

  Future<Map<String, dynamic>> extractPathOutputFromTask(
    ContextExtractor extractor,
    String outputKey,
    String taskId, {
    String? projectId,
    String? worktreePath,
  }) async {
    final task = await buildTask(taskId, projectId: projectId, worktreePath: worktreePath);
    return extractor.extract(pathOutputStep(outputKey), task);
  }

  Future<Task> buildTaskWithAssistantMessage(
    String taskId,
    String content, {
    String? projectId,
    String? workflowRunId,
    String? worktreePath,
  }) async {
    final session = await sessionService.getOrCreateMainSession();
    await messageService.insertMessage(sessionId: session.id, role: 'assistant', content: content);
    return buildTask(
      taskId,
      sessionId: session.id,
      projectId: projectId,
      workflowRunId: workflowRunId,
      worktreePath: worktreePath,
    );
  }

  /// Seeds a task whose persisted `structuredOutput` row is a pre-envelope flat
  /// payload — the shape a run started before 0.25 left behind.
  Future<Task> buildTaskWithLegacyStructuredOutput(
    String taskId,
    String structuredOutputJson, {
    String? sessionId,
  }) async {
    final agentExecutionId = 'ae-$taskId';
    final workflowRunId = 'wf-$taskId';
    await agentExecutions.create(AgentExecution(id: agentExecutionId));
    await taskService.create(
      id: taskId,
      title: 'Test',
      description: 'Test',
      autoStart: true,
      agentExecutionId: agentExecutionId,
      workflowRunId: workflowRunId,
    );
    await workflowStepExecutions.create(
      WorkflowStepExecution(
        taskId: taskId,
        agentExecutionId: agentExecutionId,
        workflowRunId: workflowRunId,
        stepIndex: 0,
        stepId: 'step1',
        structuredOutputJson: structuredOutputJson,
      ),
    );
    if (sessionId != null) {
      await taskService.updateFields(taskId, sessionId: sessionId);
    }
    return (await taskService.get(taskId))!;
  }

  /// Seeds a task whose persisted `WorkflowStepExecution.structuredOutput` is
  /// [envelope] (an execution-envelope payload, e.g.
  /// `{outputs: {...}, step_outcome: {...}, _envelopeVersion: 1}`), mirroring
  /// what the finalizer turn writes. Supports the project/run/worktree fields the
  /// filesystem-claim resolution paths need.
  Future<Task> buildTaskWithEnvelope(
    String taskId,
    Map<String, dynamic> envelope, {
    String? sessionId,
    String? projectId,
    String? worktreePath,
    String? workflowRunId,
  }) async {
    final agentExecutionId = 'ae-$taskId';
    final runId = workflowRunId ?? 'wf-$taskId';
    await agentExecutions.create(AgentExecution(id: agentExecutionId));
    await taskService.create(
      id: taskId,
      title: 'Test',
      description: 'Test',
      autoStart: true,
      agentExecutionId: agentExecutionId,
      workflowRunId: runId,
      projectId: projectId,
      configJson: _stepArtifactsConfig(workflowRunId, taskId),
    );
    if (sessionId != null) {
      await taskService.updateFields(taskId, sessionId: sessionId);
    }
    if (worktreePath != null) {
      await taskService.updateFields(taskId, worktreeJson: {'path': worktreePath});
    }
    await workflowStepExecutions.create(
      WorkflowStepExecution(
        taskId: taskId,
        agentExecutionId: agentExecutionId,
        workflowRunId: runId,
        stepIndex: 0,
        stepId: 'step1',
        structuredOutputJson: jsonEncode(envelope),
      ),
    );
    return (await taskService.get(taskId))!;
  }

  File writeFile(String root, String relativePath, String content) {
    final file = File(p.join(root, relativePath));
    file.createSync(recursive: true);
    file.writeAsStringSync(content);
    return file;
  }

  Directory createWorktree(String name) => Directory(p.join(tempDir.path, name))..createSync(recursive: true);

  Directory runtimeReviewsDir(String runId, {String? dataDir}) {
    return Directory(p.join(dataDir ?? tempDir.path, 'workflows', 'runs', runId, 'runtime-artifacts', 'reviews'))
      ..createSync(recursive: true);
  }

  String runtimeReviewPath(String runId, String fileName, {String? dataDir}) {
    return p.join(runtimeReviewsDir(runId, dataDir: dataDir).path, fileName);
  }

  String writeRuntimeReview(
    String runId,
    String fileName, {
    String content = '# Integrated Review\n',
    String? dataDir,
  }) {
    final path = runtimeReviewPath(runId, fileName, dataDir: dataDir);
    File(path).writeAsStringSync(content);
    return path;
  }

  String _stepArtifactsPath(String runId, String taskId, {String? dataDir}) => p.normalize(
    p.absolute(dataDir ?? tempDir.path, 'workflows', 'runs', runId, 'runtime-artifacts', 'steps', taskId),
  );

  Map<String, dynamic> _stepArtifactsConfig(String? runId, String taskId, {String? dataDir}) => {
    if (runId != null)
      WorkflowTaskConfig.stepArtifactsEnv: {
        stepArtifactsDirEnvVar: _stepArtifactsPath(runId, taskId, dataDir: dataDir),
      },
  };

  Directory stepArtifactsDir(String runId, String taskId, {String? dataDir}) =>
      Directory(_stepArtifactsPath(runId, taskId, dataDir: dataDir))..createSync(recursive: true);

  /// Writes a review report into the host-owned step artifacts dir and returns
  /// its absolute path — the deterministic capture source.
  String writeStepArtifact(
    String runId,
    String taskId,
    String fileName, {
    String content = '# Council Review\n',
    String? dataDir,
  }) {
    final dir = stepArtifactsDir(runId, taskId, dataDir: dataDir);
    final path = p.join(dir.path, fileName);
    File(path).writeAsStringSync(content);
    return path;
  }

  void writeWorktreeFile(Directory worktree, String relativePath, String content) {
    writeFile(worktree.path, relativePath, content);
  }

  Future<Task> createTaskWithArtifact({
    String taskId = 'task-1',
    required String name,
    required String content,
    ArtifactKind kind = ArtifactKind.document,
    String? artifactId,
  }) async {
    final task = taskId == 'task-1' ? await createTask() : await buildTask(taskId);
    final file = writeFile(p.join(tempDir.path, 'tasks', taskId, 'artifacts'), name, content);
    await taskService.addArtifact(
      id: artifactId ?? 'artifact-$taskId-${p.basename(name)}',
      taskId: taskId,
      name: name,
      kind: kind,
      path: file.path,
    );
    return task;
  }
}
