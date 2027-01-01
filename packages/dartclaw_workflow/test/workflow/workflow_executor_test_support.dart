// Shared test harness for WorkflowExecutor concern-focused test files.
//
// Each executor_*.dart file creates a [WorkflowExecutorHarness], calls its
// setUp/tearDown from the test setUp/tearDown hooks, and uses the helper
// factories directly on the harness instance.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        BashStepPolicy,
        ContextExtractor,
        ExecutableLookupExecutor,
        EventBus,
        GateEvaluator,
        KvService,
        MessageService,
        OutputConfig,
        SessionService,
        WorkflowRunRepository,
        ProviderAuthPreflight,
        SkillIntrospector,
        StepExecutionContext,
        executionEnvelopeStepOutcomeKey,
        Task,
        TaskStatus,
        TaskStatusChangedEvent,
        WorkflowContext,
        WorkflowDefinition,
        WorkflowExecutor,
        WorkflowGitIntegrationBranchResult,
        WorkflowGitLandingResult,
        WorkflowGitPort,
        WorkflowGitPromotionResult,
        WorkflowGitPromotionSuccess,
        WorkflowGitPublishResult,
        WorkflowPullRequest,
        WorkflowStartResolution,
        WorkflowLoop,
        WorkflowRoleDefaults,
        WorkflowRun,
        WorkflowSkillPreflightConfig,
        WorkflowStep,
        WorkflowTurnAdapter,
        WorkflowTurnOutcome,
        executionEnvelopeMarkerKey,
        executionEnvelopeOutputsKey,
        executionEnvelopeVersion;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show TaskService, WorkflowGitPortProcess;
import 'package:dartclaw_workflow/src/workflow/workflow_gate_feedback.dart' show WorkflowGateFeedback;
import 'package:dartclaw_core/dartclaw_core.dart' show ProjectService, WorkflowTaskService;
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show
        InMemoryAgentExecutionRepository,
        InMemoryExecutionRepositoryTransactor,
        InMemoryTaskRepository,
        InMemoryWorkflowStepExecutionRepository;
import 'package:path/path.dart' as p;

import 'package:dartclaw_workflow/testing.dart';

final class FaultOnceSessionKvService extends KvService {
  bool failNextSessionRead = false;
  String? failForSessionId;

  new({required super.filePath});

  @override
  Future<String?> get(String key) {
    if ((key.startsWith('session_cost:') && failNextSessionRead) ||
        (failForSessionId != null && key == 'session_cost:$failForSessionId')) {
      failNextSessionRead = false;
      failForSessionId = null;
      throw StateError('injected KV read failure');
    }
    return super.get(key);
  }
}

/// A [ContextExtractor] whose [extract] always throws an unexpected (generic)
/// exception — neither [MissingArtifactFailure] nor [StateError]. Used to
/// exercise the dispatchers' generic extraction-failure handling, which must
/// fail the step/item (not silently proceed) on both the single-step and map paths.
final class ThrowingContextExtractor extends ContextExtractor {
  new({
    required super.taskService,
    required super.messageService,
    required super.dataDir,
    super.workflowStepExecutionRepository,
  });

  @override
  Future<Map<String, dynamic>> extract(WorkflowStep step, Task task, {Map<String, OutputConfig>? effectiveOutputs}) =>
      throw const FormatException('simulated unexpected extraction failure');
}

/// A [ContextExtractor] whose first [failures] extractions throw [error] before
/// it delegates to the real one. Injects a post-extraction validation failure
/// with a chosen exception type, which is what the step-retry comparison keys
/// on for that arm.
final class FailFirstContextExtractor extends ContextExtractor {
  new({
    required this.error,
    this.failures = 1,
    required super.taskService,
    required super.messageService,
    required super.dataDir,
    super.workflowStepExecutionRepository,
  });

  final Object error;
  final int failures;
  int _calls = 0;

  @override
  Future<Map<String, dynamic>> extract(WorkflowStep step, Task task, {Map<String, OutputConfig>? effectiveOutputs}) {
    if (_calls++ < failures) throw error;
    return super.extract(step, task, effectiveOutputs: effectiveOutputs);
  }
}

/// Shared harness for WorkflowExecutor component tests.
///
/// Call [setUp] / [tearDown] in each test file's setUp/tearDown hooks.
/// Provides [makeExecutor], [makeRun], [makeDefinition], [completeTask],
/// and [executeAndCaptureSingleTask] utilities.
const _defaultMeasuredTokens = Object();

final class WorkflowExecutorHarness {
  late Directory tempDir;
  late String sessionsDir;
  late InMemoryTaskRepository taskRepository;
  late TaskService taskService;
  late SessionService sessionService;
  late MessageService messageService;
  late KvService kvService;
  late WorkflowRunRepository repository;
  late InMemoryAgentExecutionRepository agentExecutionRepository;
  late InMemoryWorkflowStepExecutionRepository workflowStepExecutionRepository;
  late InMemoryExecutionRepositoryTransactor executionRepositoryTransactor;
  late EventBus eventBus;
  late WorkflowExecutor executor;

  Future<void> setUp() async {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_wf_exec_test_');
    sessionsDir = p.join(tempDir.path, 'sessions');
    Directory(sessionsDir).createSync(recursive: true);

    eventBus = EventBus();
    taskRepository = InMemoryTaskRepository();
    agentExecutionRepository = InMemoryAgentExecutionRepository();
    workflowStepExecutionRepository = InMemoryWorkflowStepExecutionRepository();
    executionRepositoryTransactor = const InMemoryExecutionRepositoryTransactor();
    taskService = TaskService(
      taskRepository,
      agentExecutionRepository: agentExecutionRepository,
      executionTransactor: executionRepositoryTransactor,
      eventBus: eventBus,
    );
    repository = InMemoryWorkflowRunRepository();
    sessionService = SessionService(baseDir: sessionsDir);
    messageService = MessageService(baseDir: sessionsDir);
    kvService = KvService(filePath: p.join(tempDir.path, 'kv.json'));

    executor = makeExecutor();
  }

  Future<void> tearDown() async {
    await taskService.dispose();
    await messageService.dispose();
    await kvService.dispose();
    await eventBus.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  }

  WorkflowExecutor makeExecutor({
    WorkflowTaskService? workflowTaskService,
    ExecutionRepositoryTransactor? executionTransactor,
    WorkflowTurnAdapter? turnAdapter,
    ProjectService? projectService,
    ContextExtractor? contextExtractor,
    String? dataDir,
    bool wirePersistence = true,
    Map<String, String>? hostEnvironment,
    List<String>? bashStepEnvAllowlist,
    WorkflowGitPort? workflowGitPort,
    String? defaultWorkspaceRoot,
    SkillIntrospector? skillIntrospector,
    ProviderAuthPreflight? providerAuthPreflight,
    WorkflowSkillPreflightConfig skillPreflightConfig = const WorkflowSkillPreflightConfig(),
    WorkflowRoleDefaults? roleDefaults,
    Duration serializeRemainingSettleTimeout = const Duration(seconds: 30),
    PlatformCapabilities? platformCapabilities,
    ExecutableLookupExecutor? executableLookupExecutor,
    WorkflowGateFeedback? gateFeedback,
  }) {
    final effectiveDataDir = dataDir ?? tempDir.path;
    return WorkflowExecutor(
      executionContext: StepExecutionContext(
        taskService: workflowTaskService ?? taskService,
        eventBus: eventBus,
        kvService: kvService,
        repository: repository,
        gateEvaluator: GateEvaluator(),
        contextExtractor:
            contextExtractor ??
            ContextExtractor(
              taskService: taskService,
              messageService: messageService,
              dataDir: effectiveDataDir,
              workflowStepExecutionRepository: wirePersistence ? workflowStepExecutionRepository : null,
            ),
        turnAdapter: turnAdapter,
        skillIntrospector: skillIntrospector,
        providerAuthPreflight: providerAuthPreflight,
        skillPreflightConfig: skillPreflightConfig,
        workflowGitPort: workflowGitPort ?? WorkflowGitPortProcess(),
        taskRepository: wirePersistence ? taskRepository : null,
        agentExecutionRepository: wirePersistence ? agentExecutionRepository : null,
        workflowStepExecutionRepository: wirePersistence ? workflowStepExecutionRepository : null,
        executionTransactor: wirePersistence ? (executionTransactor ?? executionRepositoryTransactor) : null,
        gateFeedback: gateFeedback,
        projectService: projectService,
        defaultWorkspaceRoot: defaultWorkspaceRoot,
        platformCapabilities: platformCapabilities,
        executableLookupExecutor: executableLookupExecutor,
      ),
      dataDir: effectiveDataDir,
      roleDefaults: roleDefaults,
      serializeRemainingSettleTimeout: serializeRemainingSettleTimeout,
      bashStepPolicy: hostEnvironment != null || bashStepEnvAllowlist != null
          ? BashStepPolicy(
              hostEnvironment: hostEnvironment,
              envAllowlist: bashStepEnvAllowlist ?? BashStepPolicy.defaultEnvAllowlist,
            )
          : const BashStepPolicy(),
    );
  }

  WorkflowRun makeRun(WorkflowDefinition definition, {int stepIndex = 0}) {
    final now = DateTime.now();
    return WorkflowRun(
      id: 'run-1',
      definitionName: definition.name,
      status: WorkflowRunStatus.running,
      startedAt: now,
      updatedAt: now,
      currentStepIndex: stepIndex,
      definitionJson: definition.toJson(),
    );
  }

  WorkflowDefinition makeDefinition({List<WorkflowStep>? steps, int? maxTokens, List<WorkflowLoop> loops = const []}) {
    return WorkflowDefinition(
      name: 'test-workflow',
      description: 'Test workflow',
      steps:
          steps ??
          [
            const WorkflowStep(id: 'step1', name: 'Step 1', prompts: ['Do step 1']),
          ],
      loops: loops,
      maxTokens: maxTokens,
    );
  }

  /// Completes [taskId] after attaching a fresh task session and seeding the
  /// execution envelope its finalizer turn would have persisted: [outputs] as
  /// the declared outputs, and [outcome]/[reason] as the step outcome.
  ///
  /// [outcomeContent] is an assistant message for the one step kind that still
  /// speaks the inline `<step-outcome>` tag — an `emitsOwnOutcome` step, whose
  /// envelope carries no `step_outcome`. Every other step resolves its outcome
  /// from the seeded envelope. When [tokenCount] is provided, a matching
  /// `session_cost:<id>` KV entry is written so the run's token accounting
  /// observes it.
  Future<void> completeTaskWithOutcome(
    String taskId, {
    String? outcome,
    String reason = '',
    Map<String, dynamic> outputs = const {},
    String? outcomeContent,
    TaskStatus finalStatus = TaskStatus.accepted,
    Object? tokenCount = _defaultMeasuredTokens,
  }) async {
    final session = await sessionService.createSession(type: SessionType.task);
    await taskService.updateFields(taskId, sessionId: session.id);
    if (tokenCount != null) {
      final measured = identical(tokenCount, _defaultMeasuredTokens) ? 0 : tokenCount as int;
      await seedTaskUsage(taskId, session.id, measured);
    }
    if (outcomeContent != null) {
      await messageService.insertMessage(sessionId: session.id, role: 'assistant', content: outcomeContent);
    }
    if (outcome != null || outputs.isNotEmpty) {
      await seedExecutionEnvelope(taskId, {
        executionEnvelopeOutputsKey: outputs,
        if (outcome != null) executionEnvelopeStepOutcomeKey: {'outcome': outcome, 'reason': reason},
        executionEnvelopeMarkerKey: executionEnvelopeVersion,
      });
    }
    await completeTask(taskId, status: finalStatus);
  }

  /// Seeds the receipt and matching complete ledger a real turn would write.
  Future<void> seedTaskUsage(String taskId, String sessionId, int totalTokens, {int? stepTokens}) async {
    final turnId = 'turn-$taskId';
    await kvService.set(
      'session_cost:$sessionId',
      jsonEncode({'total_tokens': totalTokens, 'token_usage_complete': true, 'last_accounted_turn_id': turnId}),
    );
    final execution = await workflowStepExecutionRepository.getByTaskId(taskId);
    if (execution != null) {
      await workflowStepExecutionRepository.update(
        execution.copyWith(
          stepTokenBreakdownJson: jsonEncode({
            'inputTokensNew': stepTokens ?? totalTokens,
            'cacheReadTokens': 0,
            'outputTokens': 0,
            'turnId': turnId,
            'tokenUsageComplete': true,
          }),
        ),
      );
    }
  }

  /// Seeds the step outcome a step's finalizer envelope would carry.
  Future<void> seedStepOutcome(
    String taskId, {
    required String outcome,
    String reason = '',
    Map<String, dynamic> outputs = const {},
  }) => seedExecutionEnvelope(taskId, {
    executionEnvelopeOutputsKey: outputs,
    executionEnvelopeStepOutcomeKey: {'outcome': outcome, 'reason': reason},
    executionEnvelopeMarkerKey: executionEnvelopeVersion,
  });

  /// Seeds the declared-output envelope a step's finalizer turn would persist,
  /// so [outputs] reach workflow context through the normal extraction path.
  Future<void> seedDeclaredOutputs(String taskId, Map<String, dynamic> outputs) => seedExecutionEnvelope(taskId, {
    executionEnvelopeOutputsKey: outputs,
    executionEnvelopeMarkerKey: executionEnvelopeVersion,
  });

  /// The step id the executor recorded for [taskId], or null when unpersisted.
  Future<String?> stepIdForTask(String taskId) async =>
      (await workflowStepExecutionRepository.getByTaskId(taskId))?.stepId;

  /// Attaches a worktree to [taskId] so the dispatcher derives `<stepId>.branch`
  /// and `<stepId>.worktree_path` the way it does in production.
  Future<void> attachWorktree(String taskId) async {
    // A task that already settled cannot take field updates; skipping keeps the
    // helper usable from a listener that also sees terminal transitions.
    final task = await taskService.get(taskId);
    if (task == null || task.status.terminal) return;
    await taskService.updateFields(
      taskId,
      worktreeJson: {
        'path': p.join(tempDir.path, 'worktrees', taskId),
        'branch': 'story-branch-$taskId',
        'createdAt': DateTime.now().toIso8601String(),
      },
    );
  }

  /// Seeds a failed merge-resolve result when [taskId] belongs to a synthetic
  /// merge-resolve step, so the coordinator reads `merge_resolve.*` through the
  /// step's declared outputs. Any other task is left alone – a coding step's
  /// `<id>.branch` is produced by the dispatcher from the task's worktree.
  Future<void> seedMergeResolveFailure(String taskId) async {
    final stepId = await stepIdForTask(taskId);
    // An unresolvable step id means the executor's persistence ordering moved and
    // this helper would stop injecting anything — fail rather than pass vacuously.
    if (stepId == null) throw StateError('no persisted step execution for task $taskId');
    if (!stepId.startsWith('_merge_resolve_')) return;
    await seedDeclaredOutputs(taskId, const {
      'merge_resolve.outcome': 'failed',
      'merge_resolve.error_message': 'simulated failure',
      'merge_resolve.resolution_summary': '',
    });
  }

  /// Overwrites the executor-created `WorkflowStepExecution.structuredOutput`
  /// for [taskId] with [envelope], standing in for what the no-tools finalizer
  /// turn persists. Call from the queued-task listener before completing the
  /// task so outcome/output resolution reads the envelope.
  Future<void> seedExecutionEnvelope(String taskId, Map<String, dynamic> envelope) async {
    final wse = await workflowStepExecutionRepository.getByTaskId(taskId);
    await workflowStepExecutionRepository.update(wse!.copyWith(structuredOutputJson: jsonEncode(envelope)));
  }

  /// The persisted serialize-remaining state of [runId], or null when the run never serialized.
  Future<Map<String, dynamic>?> serializeState(String runId) async {
    final data = (await repository.getById(runId))?.contextJson['data'] as Map?;
    return (data?['_merge_resolve.serializeRemaining'] as Map?)?.cast<String, dynamic>();
  }

  /// Completes once [runId] has persisted a serialize-remaining transition.
  Future<void> untilSerializing(String runId) async {
    while (await serializeState(runId) == null) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  /// Simulates task completion: queued → running → [review →] terminal.
  Future<void> completeTask(String taskId, {TaskStatus status = TaskStatus.accepted}) async {
    try {
      await taskService.transition(taskId, TaskStatus.running, trigger: 'test');
    } on StateError {
      // May already be running.
    }
    if (status == TaskStatus.accepted || status == TaskStatus.rejected) {
      try {
        await taskService.transition(taskId, TaskStatus.review, trigger: 'test');
      } on StateError {
        // May already be in review.
      }
    }
    await taskService.transition(taskId, status, trigger: 'test');
  }

  Future<Task> executeAndCaptureSingleTask({
    required WorkflowDefinition definition,
    required WorkflowContext context,
    String runId = 'run-capture',
  }) async {
    final run = makeRun(definition).copyWith(id: runId, variablesJson: context.variables);
    await repository.insert(run);

    final taskCompleter = Completer<Task>();
    final sub = eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((e) async {
      await Future<void>.delayed(Duration.zero);
      final task = await taskService.get(e.taskId);
      if (task != null && !taskCompleter.isCompleted) {
        taskCompleter.complete(task);
      }
      await completeTask(e.taskId);
    });

    await executor.execute(run, definition, context);
    await sub.cancel();
    return taskCompleter.future;
  }
}

/// Builds a [WorkflowTurnAdapter] whose turn primitives are the standard
/// no-op fakes shared by the executor component suites: [reserveTurn] yields a
/// fixed turn id, [executeTurn] is a no-op, and [waitForOutcome] reports a
/// `completed` turn. Git seams default to a successful integration-branch
/// bootstrap and successful promotion; pass [initializeWorkflowGit],
/// [promoteWorkflowBranch], or [cleanupWorkflowGit] to override a specific
/// seam (e.g. a conflict/error promotion or a cleanup-call recorder).
///
/// The remaining seams ([resolveStartContext], [publishWorkflowBranch], [landWorkflowBranch],
/// [cleanupWorktreeForRetry], [captureWorkflowBranchSha],
/// [captureAndCleanWorktreeForRetry], [runResolverAttemptUnderLock]) are plain
/// pass-throughs: left null unless overridden, so merge-resolve / publish /
/// start-context suites can supply just the seam they exercise without
/// re-inlining the no-op turn primitives or the git-bootstrap default.
WorkflowTurnAdapter standardTurnAdapter({
  String turnId = 'turn-1',
  String integrationBranch = 'dartclaw/integration/test',
  String? workflowWorkspaceDir,
  Future<WorkflowStartResolution> Function(
    WorkflowDefinition definition,
    Map<String, String> variables, {
    String? projectId,
    bool allowDirtyLocalPath,
    required bool Function({required bool localEndingAvailable}) mayPublish,
  })?
  resolveStartContext,
  Future<WorkflowGitIntegrationBranchResult> Function({
    required String runId,
    required String projectId,
    required String baseRef,
    required bool perMapItem,
  })?
  initializeWorkflowGit,
  Future<WorkflowGitPromotionResult> Function({
    required String runId,
    required String projectId,
    required String branch,
    required String integrationBranch,
    required String strategy,
    String? storyId,
  })?
  promoteWorkflowBranch,
  Future<WorkflowGitPublishResult> Function({
    required String runId,
    required String projectId,
    required String branch,
    required String? pullRequestBase,
    required bool pushOnly,
    WorkflowPullRequest? pullRequest,
  })?
  publishWorkflowBranch,
  Future<WorkflowGitLandingResult> Function({
    required String runId,
    required String projectId,
    required String branch,
    required String baseRef,
    required bool moveBase,
  })?
  landWorkflowBranch,
  Future<List<String>> Function({required String runId, required String projectId})? uncommittedWorktrees,
  Future<void> Function({
    required String runId,
    required String projectId,
    required String status,
    required bool preserveWorktrees,
  })?
  cleanupWorkflowGit,
  Future<String?> Function({required String projectId, required String branch, required String preAttemptSha})?
  cleanupWorktreeForRetry,
  Future<String?> Function({required String projectId, required String branch})? captureWorkflowBranchSha,
  Future<({String? sha, bool isDirty, String? cleanupError})> Function({
    required String projectId,
    required String branch,
    String? preAttemptSha,
  })?
  captureAndCleanWorktreeForRetry,
  Future<T> Function<T>({required String projectId, required Future<T> Function() body})? runResolverAttemptUnderLock,
}) {
  return WorkflowTurnAdapter(
    reserveTurn: (_) => Future.value(turnId),
    executeTurn: (sessionId, turnId, messages, {required source}) {},
    waitForOutcome: (sessionId, turnId) async => const WorkflowTurnOutcome(status: 'completed'),
    workflowWorkspaceDir: workflowWorkspaceDir,
    resolveStartContext: resolveStartContext,
    initializeWorkflowGit:
        initializeWorkflowGit ??
        ({required runId, required projectId, required baseRef, required perMapItem}) async =>
            WorkflowGitIntegrationBranchResult(integrationBranch: integrationBranch),
    promoteWorkflowBranch:
        promoteWorkflowBranch ??
        ({
          required runId,
          required projectId,
          required branch,
          required integrationBranch,
          required strategy,
          String? storyId,
        }) async => const WorkflowGitPromotionSuccess(commitSha: 'abc123'),
    publishWorkflowBranch: publishWorkflowBranch,
    landWorkflowBranch: landWorkflowBranch,
    uncommittedWorktrees: uncommittedWorktrees,
    cleanupWorkflowGit: cleanupWorkflowGit,
    cleanupWorktreeForRetry: cleanupWorktreeForRetry,
    captureWorkflowBranchSha: captureWorkflowBranchSha,
    captureAndCleanWorktreeForRetry: captureAndCleanWorktreeForRetry,
    runResolverAttemptUnderLock: runResolverAttemptUnderLock,
  );
}
