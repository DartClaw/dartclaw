import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart'
    show
        EventBus,
        KvService,
        MessageService,
        ReviewFeedback,
        ReviewFeedbackResolution,
        RunOrigin,
        Task,
        TaskStatus,
        WorkflowApprovalResolvedEvent,
        WorkflowRunStatusChangedEvent,
        WorkflowTaskService;

import 'workflow_definition.dart'
    show
        WorkflowDefinition,
        WorkflowGitStrategy,
        WorkflowGitWorktreeMode,
        WorkflowGitWorktreeStrategy,
        WorkflowTaskType;
import 'workflow_run.dart' show WorkflowExecutionCursor, WorkflowExecutionCursorNodeType, WorkflowRun;
import 'workflow_run_repository.dart' show WorkflowRunRepository, WorkflowRunChangeSource, WorkflowRunOwnershipLost;

import 'package:logging/logging.dart';
import 'package:uuid/uuid.dart';

import 'workflow_context.dart';
import 'workflow_execution_surface_hold.dart';
import 'workflow_output_contract.dart';
import 'workflow_publish_choice.dart';
import 'workflow_approval_interaction.dart';
import 'workflow_approval_policy.dart';
import 'workflow_cleanup_policy.dart';
import 'context_extractor.dart';
import '../skills/provider_auth_preflight.dart';
import 'gate_evaluator.dart';
import 'skill_introspector.dart';
import 'step_config_resolver.dart';
import 'workflow_executor.dart';
import 'workflow_context_persistence.dart';
import 'workflow_gate_feedback.dart';
import 'workflow_git_lifecycle.dart' show cleanupWorkflowGit, withKeptWorktrees;
import 'workflow_failure.dart' show workflowExhaustedLoop;
import 'workflow_run_paths.dart';
import 'workflow_service_deps.dart';
import 'workflow_view_helpers.dart' show WorkflowRevisionState, workflowRevisionState;
import 'workflow_turn_adapter.dart';
import 'bash_process_owner.dart';
import 'bash_step_runner.dart' show retryOwnedBashProcesses;

part 'workflow_recovery.dart';

/// Returns the required variables that are missing from [variables], applying
/// the single canonical rule shared by standalone starts and the server start
/// route: a variable is missing only when it is `required`, has no
/// `defaultValue`, and is not present in [variables]. Order follows the
/// definition's declaration order.
List<String> missingRequiredWorkflowVariables(WorkflowDefinition definition, Map<String, String> variables) {
  final missing = <String>[];
  for (final entry in definition.variables.entries) {
    if (entry.value.required && entry.value.defaultValue == null && !variables.containsKey(entry.key)) {
      missing.add(entry.key);
    }
  }
  return missing;
}

/// The canonical aggregate error message for a non-empty [missing] list.
String missingRequiredWorkflowVariablesMessage(List<String> missing) =>
    'Missing required variable(s): ${missing.join(', ')}';

/// Public API facade for workflow lifecycle management.
///
/// Owns workflow-run persistence, tracks in-memory execution coordination
/// (`_cancelFlags`, `_activeExecutors`, approval timers), and delegates the
/// per-run execution loop to [WorkflowExecutor]. Callers use this service to
/// start, pause, resume, cancel, and recover runs safely across restarts.
class WorkflowService {
  static final _log = Logger('WorkflowService');

  final WorkflowRunRepository _repository;
  final WorkflowTaskService _taskService;
  final Future<void> Function(Task task)? _stopWorkflowTask;
  final bool Function(String taskId)? _isWorkflowTaskStopConfirmed;
  final _pausingRuns = <String>{};
  final MessageService _messageService;
  final WorkflowTurnAdapter? _turnAdapter;
  final WorkflowGitContext? _gitContext;
  final EventBus _eventBus;
  final KvService _kvService;
  final String _dataDir;
  final Uuid _uuid;
  final WorkflowRoleDefaults _roleDefaults;
  final WorkflowApprovalPolicy _approvalPolicyDefault;
  final StructuredOutputFallbackRecorder? _structuredOutputFallbackRecorder;
  final SkillIntrospector? _skillIntrospector;
  final ProviderAuthPreflight? _providerAuthPreflight;
  final WorkflowSkillPreflightConfig _skillPreflightConfig;
  final WorkflowPersistencePorts? _persistencePorts;
  final WorkflowGateFeedback? _gateFeedback;
  final Map<String, String>? _hostEnvironment;
  final List<String>? _bashStepEnvAllowlist;
  final List<String>? _bashStepExtraStripPatterns;
  final BashProcessOwner _bashProcessOwner;
  final String? Function(RunOrigin origin)? _workRefusal;

  // Cancellation tokens per run ID.
  final _cancelFlags = <String, bool>{};

  // Tasks earlier owners left running; they never ran here, so dispose must not cancel them.
  final _interruptedTaskIds = <String>{};

  // A run can resume while the previous executor is still closing its status watcher.
  final Map<String, Set<Future<void>>> _activeExecutors;

  // Approval timeout timers keyed by "<runId>:<stepId>".
  final _approvalTimeoutTimers = <String, Timer>{};

  // Tail of each run's resolution chain; see [_withRunLock].
  final _runLocks = <String, Future<void>>{};

  /// Upper bound on transition attempts when promoting a queued child task to
  /// `running` during [dispose]. A persistent storage/service transition
  /// conflict would otherwise keep `dispose()` retrying indefinitely; once this
  /// bound is hit, promotion is abandoned and dispose falls back to a direct
  /// cancellation of the still-queued task, so the awaited executor drains and
  /// shutdown always makes progress.
  static const int maxDisposePromotionAttempts = 8;

  new({
    required WorkflowRunRepository repository,
    required WorkflowTaskService taskService,
    required MessageService messageService,
    required WorkflowPersistencePorts persistencePorts,
    WorkflowTurnAdapter? turnAdapter,
    WorkflowGitContext? gitContext,
    required EventBus eventBus,
    required KvService kvService,
    required String dataDir,
    WorkflowServiceOptions options = const WorkflowServiceOptions(),
  }) : this._(
         repository: repository,
         taskService: taskService,
         messageService: messageService,
         turnAdapter: turnAdapter,
         gitContext: gitContext,
         eventBus: eventBus,
         kvService: kvService,
         dataDir: dataDir,
         persistencePorts: persistencePorts,
         options: options,
       );

  new lifecycleOnly({
    required WorkflowRunRepository repository,
    required WorkflowTaskService taskService,
    required MessageService messageService,
    WorkflowTurnAdapter? turnAdapter,
    WorkflowGitContext? gitContext,
    required EventBus eventBus,
    required KvService kvService,
    required String dataDir,
    WorkflowServiceOptions options = const WorkflowServiceOptions(),
    Map<String, Future<void>>? debugSeedActiveExecutors,
    BashProcessOwner? debugBashProcessOwner,
  }) : this._(
         repository: repository,
         taskService: taskService,
         messageService: messageService,
         turnAdapter: turnAdapter,
         gitContext: gitContext,
         eventBus: eventBus,
         kvService: kvService,
         dataDir: dataDir,
         options: options,
         debugSeedActiveExecutors: debugSeedActiveExecutors,
         debugBashProcessOwner: debugBashProcessOwner,
       );

  new _({
    required WorkflowRunRepository repository,
    required WorkflowTaskService taskService,
    required MessageService messageService,
    WorkflowTurnAdapter? turnAdapter,
    WorkflowGitContext? gitContext,
    required EventBus eventBus,
    required KvService kvService,
    required String dataDir,
    WorkflowPersistencePorts? persistencePorts,
    required WorkflowServiceOptions options,
    // Test-only: pre-populate the active-executor drain set so a unit test can
    // hold a controllable in-flight executor future and assert that [dispose]
    // awaits it before returning.
    Map<String, Future<void>>? debugSeedActiveExecutors,
    BashProcessOwner? debugBashProcessOwner,
  }) : _activeExecutors = debugSeedActiveExecutors?.map((runId, future) => MapEntry(runId, {future})) ?? {},
       _repository = repository,
       _taskService = taskService,
       _stopWorkflowTask = options.stopWorkflowTask,
       _isWorkflowTaskStopConfirmed = options.isWorkflowTaskStopConfirmed,
       _messageService = messageService,
       _turnAdapter = turnAdapter,
       _gitContext = gitContext,
       _eventBus = eventBus,
       _kvService = kvService,
       _dataDir = dataDir,
       _roleDefaults = options.roleDefaults,
       _approvalPolicyDefault = options.approvalPolicyDefault,
       _structuredOutputFallbackRecorder = options.structuredOutputFallbackRecorder,
       _skillIntrospector = options.skillIntrospector,
       _providerAuthPreflight = options.providerAuthPreflight,
       _workRefusal = options.workRefusal,
       _skillPreflightConfig = options.skillPreflightConfig,
       _persistencePorts = persistencePorts,
       _gateFeedback = switch (persistencePorts) {
         WorkflowPersistencePorts(:final reviewFeedback?, :final executionRepositoryTransactor) => WorkflowGateFeedback(
           reviewFeedback,
           executionRepositoryTransactor,
         ),
         _ => null,
       },
       _hostEnvironment = options.hostEnvironment,
       _bashStepEnvAllowlist = options.bashStepEnvAllowlist,
       _bashStepExtraStripPatterns = options.bashStepExtraStripPatterns,
       _bashProcessOwner = debugBashProcessOwner ?? BashProcessOwner(),
       _uuid = options.uuid ?? const Uuid();

  /// The provider-auth gate every executor this service spawns applies, or
  /// `null` when the host lane installed none.
  ///
  /// The in-engine preflight is skipped outright when this is `null`, so a lane
  /// that installs none spawns provider CLIs with no credential gate and no
  /// remediation — and nothing else about the service differs until a real turn
  /// spawns. Readable so a host lane can assert on the gate it installed.
  ProviderAuthPreflight? get providerAuthPreflight => _providerAuthPreflight;

  /// Starts a new workflow run from a parsed definition.
  ///
  /// Validates required variables, creates the run, and spawns the executor
  /// in the background. Returns the created [WorkflowRun]. The run records
  /// [origin] in its initial insert, before any run event fires.
  ///
  /// An [inline] start of a publishing definition always ends locally, whatever its publish condition says. Throws an
  /// [ArgumentError], inserting no run, where the host rules a local ending out.
  Future<WorkflowRun> start(
    WorkflowDefinition definition,
    Map<String, String> variables, {
    required RunOrigin origin,
    String? projectId,
    bool allowDirtyLocalPath = false,
    bool inline = false,
    WorkflowApprovalPolicy? approvals,
  }) async {
    if (_workRefusal?.call(origin) case final refusal?) throw StateError(refusal);
    // A projectId supplied out-of-band satisfies a declared PROJECT variable
    // before validation, mirroring the server start route so required-variable
    // validation is mode-independent.
    final trimmedProjectId = projectId?.trim();
    final providedVariables = <String, String>{...variables};
    if (trimmedProjectId != null &&
        trimmedProjectId.isNotEmpty &&
        definition.variables.containsKey('PROJECT') &&
        !providedVariables.containsKey('PROJECT')) {
      providedVariables['PROJECT'] = trimmedProjectId;
    }

    // Validate required variables (shared rule with the server start route).
    final missing = missingRequiredWorkflowVariables(definition, providedVariables);
    if (missing.isNotEmpty) {
      throw ArgumentError(missingRequiredWorkflowVariablesMessage(missing));
    }

    // Apply defaults for optional variables.
    final resolvedVariables = <String, String>{
      for (final entry in definition.variables.entries)
        if (entry.value.defaultValue != null) entry.key: entry.value.defaultValue!,
      ...providedVariables,
    };

    final resolver = _turnAdapter?.resolveStartContext;
    var localEndingAvailable = true;
    if (resolver != null) {
      final resolution = await resolver(
        definition,
        resolvedVariables,
        projectId: trimmedProjectId,
        allowDirtyLocalPath: allowDirtyLocalPath,
        mayPublish: ({required localEndingAvailable}) =>
            !inline &&
            startMayPublish(definition, resolvedVariables, GateEvaluator(), localEndingAvailable: localEndingAvailable),
      );
      localEndingAvailable = resolution.localEndingAvailable;
      final resolvedProjectId = resolution.projectId?.trim();
      if (resolvedProjectId != null && resolvedProjectId.isNotEmpty) {
        if (definition.variables.containsKey('PROJECT')) {
          resolvedVariables['PROJECT'] = resolvedProjectId;
        }
      }
      final resolvedBranch = resolution.branch?.trim();
      if (resolvedBranch != null && resolvedBranch.isNotEmpty && definition.variables.containsKey('BRANCH')) {
        resolvedVariables['BRANCH'] = resolvedBranch;
      }
      if (resolution.pullRequestBase case final base?) resolvedVariables['BASE_BRANCH'] = base;
    }

    final now = DateTime.now();
    final runId = _uuid.v4();
    final effectiveApprovals = approvals ?? _approvalPolicyDefault;
    final context = WorkflowContext(
      variables: resolvedVariables,
      data: {
        workflowApprovalsContextKey: effectiveApprovals.yamlValue,
        if (definition.gitStrategy?.publish == true)
          workflowPublishLocalEndingKey: workflowLocalEndingStatement(available: localEndingAvailable),
      },
    );

    var effectiveDefinition = definition;
    if (inline) effectiveDefinition = _applyInlineMode(effectiveDefinition);
    _ensureTaskPersistenceAvailable(_persistencePorts, effectiveDefinition);

    // Create run in pending status.
    var run = WorkflowRun(
      id: runId,
      definitionName: definition.name,
      status: WorkflowRunStatus.pending,
      variablesJson: resolvedVariables,
      startedAt: now,
      updatedAt: now,
      definitionJson: effectiveDefinition.toJson(),
      contextJson: {workflowApprovalsContextKey: effectiveApprovals.yamlValue, ...context.toJson()},
      origin: origin,
    );
    // An inline start drops the definition's publish, so its choice is settled here. A definition that declares an
    // inline worktree itself keeps its publish and is decided by the executor like any other.
    if (definition.gitStrategy?.publish == true &&
        effectiveDefinition.gitStrategy?.publish != true &&
        isInlineWorkflowRun(run)) {
      context[workflowPublishChoiceKey] = WorkflowPublishChoice.local.name;
      final refusal = localEndingRefusal(context, projectId: workflowRunProjectId(run) ?? trimmedProjectId);
      if (refusal != null) throw ArgumentError(refusal);
      context[workflowPublishLocalReasonKey] = workflowInlineLocalReason;
      run = run.copyWith(contextJson: {...run.contextJson, ...context.toJson()});
    }
    await _repository.insert(run);

    return _withRunLock(runId, () async {
      run = run.copyWith(status: WorkflowRunStatus.running, updatedAt: DateTime.now());
      if (!await _repository.update(run, expectedStatus: WorkflowRunStatus.pending)) {
        throw StateError('Workflow status changed before start: $runId');
      }

      await persistWorkflowContext(dataDir: _dataDir, runId: runId, context: context);

      _fireStatusChanged(
        runId: runId,
        definitionName: definition.name,
        oldStatus: WorkflowRunStatus.pending,
        newStatus: WorkflowRunStatus.running,
      );

      _spawnExecutor(run, effectiveDefinition, context);

      return run;
    });
  }

  /// Holds the checkpoint and, for connected runs, confirms task execution has stopped.
  Future<WorkflowRun> pause(String runId) async {
    final stopTask = _stopWorkflowTask;
    if (stopTask == null) return _hold(runId);
    _requirePauseConfirmed(runId);
    _pausingRuns.add(runId);
    try {
      await _withRunLock(runId, () => _hold(runId, confirmStop: true));

      final stoppingTaskIds = <String>{};
      final unconfirmedTaskIds = <String>{};
      Future<void> stopKnownTasks() async {
        final tasks = (await _taskService.listByWorkflowRunIds([runId])).toList()
          ..sort((first, second) => first.createdAt.compareTo(second.createdAt));
        await Future.wait(
          tasks.where((task) => stoppingTaskIds.add(task.id)).map((task) async {
            try {
              await stopTask(task);
            } catch (error, stackTrace) {
              _log.warning('Could not confirm stop for workflow task ${task.id}', error, stackTrace);
              unconfirmedTaskIds.add(task.id);
            }
          }),
        );
      }

      // Stop existing tasks even if a Bash sibling keeps the executor busy.
      // Its drain closes the race with a dispatch still inserting a task.
      final stopping = stopKnownTasks();
      final executors = _activeExecutors[runId];
      await Future.wait([
        stopping,
        if (executors != null) Future.wait(executors).then((_) => stopKnownTasks()),
      ], eagerError: true);
      // A stopping task can finish binding its worktree after the hold.
      final paused = await _requireRun(runId);
      if (paused.status != WorkflowRunStatus.paused || !paused.executionStopPending) {
        throw StateError('Workflow status changed before pause stop was recorded: $runId');
      }
      final pendingIds = unconfirmedTaskIds.toList()..sort();
      final contextJson = {...paused.contextJson}..remove(WorkflowRun.stopPendingKey);
      if (pendingIds.isNotEmpty) contextJson[WorkflowRun.stopPendingKey] = pendingIds;
      final settled = paused.copyWith(contextJson: contextJson, updatedAt: DateTime.now());
      if (!await _repository.update(settled, expectedStatus: paused.status, expectedUpdatedAt: paused.updatedAt)) {
        throw StateError('Workflow status changed before pause stop was recorded: $runId');
      }
      if (pendingIds.isNotEmpty) {
        throw StateError('Workflow run remains paused. Could not confirm stop for tasks ${pendingIds.join(', ')}.');
      }
      return settled;
    } finally {
      _pausingRuns.remove(runId);
    }
  }

  Future<WorkflowRun> _hold(String runId, {bool confirmStop = false}) async {
    var run = await _requireRun(runId);
    WorkflowRun? paused;
    while (run.status == WorkflowRunStatus.running) {
      if (!confirmStop) {
        paused = await _repository.transitionStatus(
          runId,
          expectedStatus: WorkflowRunStatus.running,
          status: WorkflowRunStatus.paused,
        );
        break;
      }
      final pending = run.copyWith(
        status: WorkflowRunStatus.paused,
        contextJson: {...run.contextJson, WorkflowRun.stopPendingKey: true},
        updatedAt: DateTime.now(),
      );
      if (await _repository.update(pending, expectedStatus: run.status, expectedUpdatedAt: run.updatedAt)) {
        paused = pending;
        break;
      }
      run = await _requireRun(runId);
    }
    if (paused == null) {
      throw StateError('Cannot pause workflow in ${run.status.name} state (only running workflows can be paused)');
    }
    _cancelFlags[runId] = true;
    _fireStatusChanged(
      runId: runId,
      definitionName: run.definitionName,
      oldStatus: run.status,
      newStatus: WorkflowRunStatus.paused,
    );
    return paused;
  }

  /// Resumes a paused workflow.
  ///
  /// Detects loop, parallel-failure, and approval-pause state from [run.contextJson]
  /// and resumes accordingly. Otherwise re-runs from [run.currentStepIndex].
  ///
  /// When resuming an approval-paused run, records the approval as accepted and fires
  /// [WorkflowApprovalResolvedEvent].
  ///
  /// Resolutions of one run are serialized. With [expect], the step, nonce and
  /// post must match the run's live approval interaction; with [expect] or
  /// [resolver], a refusal throws [WorkflowApprovalRefused] rather than
  /// [StateError], and [resolver] is recorded on the consumed interaction.
  /// [mayAct] checks the current origin under the run lock before scoped actions.
  ///
  /// Web/API approval of an execution-surface hold requires the
  /// [executionSurfaceCandidate] the operator reviewed.
  ///
  /// [takeOver] also accepts a `running` run and retires the task rows its
  /// previous owner left unfinished. Only a caller that holds exclusive
  /// ownership of the run store may pass it, because nothing else tells a dead
  /// owner's run from a live one.
  Future<WorkflowRun> resume(
    String runId, {
    WorkflowApprovalExpectation? expect,
    bool Function(RunOrigin)? mayAct,
    WorkflowApprovalResolver? resolver,
    String? executionSurfaceCandidate,
    bool takeOver = false,
  }) async {
    _requirePauseConfirmed(runId, approvalResolution: expect != null || resolver != null);
    return _withRunLock(
      runId,
      () => _resume(
        runId,
        expect: expect,
        mayAct: mayAct,
        resolver: resolver,
        executionSurfaceCandidate: executionSurfaceCandidate,
        takeOver: takeOver,
      ),
    );
  }

  void _requirePauseConfirmed(String runId, {WorkflowRun? run, bool approvalResolution = false}) {
    if (!_pausingRuns.contains(runId)) {
      if (run == null || !run.executionStopPending) return;
      final isConfirmed = _isWorkflowTaskStopConfirmed;
      final pendingIds = run.unconfirmedStopTaskIds;
      if (isConfirmed != null && pendingIds.isNotEmpty && pendingIds.every(isConfirmed)) return;
    }
    const message = 'Workflow is waiting for execution stop confirmation. Retry resume after the stop is confirmed.';
    if (approvalResolution) throw const WorkflowApprovalRefused(WorkflowApprovalRefusal.stopUnconfirmed, message);
    throw StateError(message);
  }

  Future<WorkflowRun> _resume(
    String runId, {
    WorkflowApprovalExpectation? expect,
    bool Function(RunOrigin)? mayAct,
    WorkflowApprovalResolver? resolver,
    String? executionSurfaceCandidate,
    required bool takeOver,
  }) async {
    var run = await _requireRun(runId, mayAct: mayAct);
    _requireWorkContinuation(run, approvalResolution: expect != null || resolver != null);
    _requirePauseConfirmed(runId, run: run, approvalResolution: expect != null || resolver != null);
    if (expect != null) _checkExpectation(run, expect);
    final resumable =
        run.status == WorkflowRunStatus.paused ||
        run.status == WorkflowRunStatus.awaitingApproval ||
        (takeOver && run.status == WorkflowRunStatus.running);
    if (!resumable) {
      final message =
          'Cannot resume workflow in ${run.status.name} state '
          '(only paused or awaitingApproval workflows can be resumed)';
      if (expect == null && resolver == null) throw StateError(message);
      throw WorkflowApprovalRefused(_refusalForSettledRun(run), message);
    }

    final pendingApprovalStepId = run.contextJson['_approval.pending.stepId'] as String?;
    _checkExecutionSurfaceApproval(
      WorkflowExecutionSurfaceHold.read(run.contextJson),
      pendingApprovalStepId: pendingApprovalStepId,
      candidate: executionSurfaceCandidate,
      expect: expect,
      source: resolver?.source,
    );
    if (takeOver) await _retireUnfinishedTasks(runId);
    if (pendingApprovalStepId != null) {
      run = await _recordApprovalResolution(
        run: run,
        stepId: pendingApprovalStepId,
        approved: true,
        resolver: resolver,
      );
    }

    // Load definition from snapshot.
    final definition = WorkflowDefinition.fromJson(run.definitionJson);
    _ensureTaskPersistenceAvailable(_persistencePorts, definition);

    final executionCursor = _resumeCursor(run, definition);
    final context = await _loadResumeContext(run, executionCursor);
    final resumeStepIndex = executionCursor?.stepIndex ?? run.currentStepIndex;
    _logResumeCursor(run, executionCursor, action: 'Resuming');
    await _rehydrateWorkflowWorktreeBinding(run);

    final failingStepId = _stepIdForRetry(run, definition, executionCursor);
    final clearFailedStep = failingStepId != null && context['$failingStepId.status'] == 'failed';
    if (clearFailedStep) {
      context.remove('$failingStepId.status');
      context.remove('$failingStepId.error');
      context.remove('step.$failingStepId.outcome');
      context.remove('step.$failingStepId.outcome.reason');
      await persistWorkflowContext(dataDir: _dataDir, runId: runId, context: context);
    }

    // Transition to running.
    final running = run.copyWith(
      status: WorkflowRunStatus.running,
      errorMessage: null,
      contextJson: _snapshotContextJson(
        run.contextJson,
        context,
        removeFlatKeys: {
          WorkflowRun.stopPendingKey,
          if (clearFailedStep) '$failingStepId.status',
          if (clearFailedStep) '$failingStepId.error',
          if (clearFailedStep) 'step.$failingStepId.outcome',
          if (clearFailedStep) 'step.$failingStepId.outcome.reason',
        },
      ),
      updatedAt: DateTime.now(),
    );
    if (!await _repository.update(running, expectedStatus: run.status, expectedUpdatedAt: run.updatedAt)) {
      throw StateError('Workflow status changed before resume: $runId');
    }
    _cancelFlags.remove(runId);

    _fireStatusChanged(
      runId: runId,
      definitionName: run.definitionName,
      oldStatus: run.status,
      newStatus: WorkflowRunStatus.running,
    );

    _spawnExecutor(running, definition, context, startFromStepIndex: resumeStepIndex, startCursor: executionCursor);

    return running;
  }

  void _checkExecutionSurfaceApproval(
    WorkflowExecutionSurfaceHold? hold, {
    required String? pendingApprovalStepId,
    required String? candidate,
    required WorkflowApprovalExpectation? expect,
    required WorkflowApprovalSource? source,
  }) {
    if (hold == null && candidate == null) return;
    if (hold != null && (source == WorkflowApprovalSource.tool || source == null)) {
      throw const WorkflowApprovalRefused(
        WorkflowApprovalRefusal.personRequired,
        'Execution surface changes require a person. Review the changes and resume this run in the web UI or through the API.',
      );
    }
    if (hold == null) {
      throw const WorkflowApprovalRefused(
        WorkflowApprovalRefusal.invalidNonce,
        'This run has no pending execution-surface review. Resume it without a candidate.',
      );
    }
    if (pendingApprovalStepId == null ||
        (candidate != null && candidate != hold.candidate) ||
        (source == WorkflowApprovalSource.web && candidate == null) ||
        (source == WorkflowApprovalSource.button && expect == null)) {
      throw const WorkflowApprovalRefused(
        WorkflowApprovalRefusal.invalidNonce,
        'Execution surface changes have a different pending review. Reload the run and review the current changes.',
      );
    }
  }

  /// Retries a failed workflow from its persisted resume cursor.
  Future<WorkflowRun> retry(String runId) async {
    var run = await _requireRun(runId);
    _requireWorkContinuation(run);
    if (run.status != WorkflowRunStatus.failed) {
      throw StateError('Cannot retry workflow in ${run.status.name} state (only failed workflows can be retried)');
    }

    final definition = WorkflowDefinition.fromJson(run.definitionJson);
    if (workflowExhaustedLoop(run, definition) case final exhausted?) {
      throw StateError(
        'Cannot retry after loop "${exhausted.id}" reached its iteration limit. Correct the failure and start a new run.',
      );
    }
    _ensureTaskPersistenceAvailable(_persistencePorts, definition);
    final executionCursor = _resumeCursor(run, definition);
    final context = await _loadResumeContext(run, executionCursor);
    final retryStepIndex = executionCursor?.stepIndex ?? run.currentStepIndex;
    _logResumeCursor(run, executionCursor, action: 'Retrying');
    await _rehydrateWorkflowWorktreeBinding(run);

    final failingStepId = _stepIdForRetry(run, definition, executionCursor);
    if (failingStepId != null) {
      context.remove('$failingStepId.status');
      context.remove('$failingStepId.error');
      context.remove('step.$failingStepId.outcome');
      context.remove('step.$failingStepId.outcome.reason');
    }
    await persistWorkflowContext(dataDir: _dataDir, runId: runId, context: context);

    final running = run.copyWith(
      status: WorkflowRunStatus.running,
      errorMessage: null,
      completedAt: null,
      contextJson: _snapshotContextJson(
        run.contextJson,
        context,
        removeFlatKeys: {
          if (failingStepId != null) '$failingStepId.status',
          if (failingStepId != null) '$failingStepId.error',
          if (failingStepId != null) 'step.$failingStepId.outcome',
          if (failingStepId != null) 'step.$failingStepId.outcome.reason',
        },
      ),
      updatedAt: DateTime.now(),
    );
    if (!await _repository.update(
      running,
      expectedStatus: WorkflowRunStatus.failed,
      expectedUpdatedAt: run.updatedAt,
    )) {
      throw StateError('Workflow status changed before retry: $runId');
    }
    _cancelFlags.remove(runId);

    _fireStatusChanged(
      runId: runId,
      definitionName: run.definitionName,
      oldStatus: run.status,
      newStatus: WorkflowRunStatus.running,
    );

    _spawnExecutor(running, definition, context, startFromStepIndex: retryStepIndex, startCursor: executionCursor);
    return running;
  }

  /// Cancels a workflow. Force-cancels running child tasks via task transition.
  ///
  /// When cancelling an approval-paused run, [feedback] is stored as rejection
  /// feedback and [WorkflowApprovalResolvedEvent] is fired with `approved: false`.
  ///
  /// [expect] and [resolver] behave as for [resume]; a terminal or missing run
  /// is refused when either is given, and a silent no-op otherwise.
  Future<void> cancel(
    String runId, {
    String? feedback,
    WorkflowApprovalExpectation? expect,
    bool Function(RunOrigin)? mayAct,
    WorkflowApprovalResolver? resolver,
  }) =>
      _withRunLock(runId, () => _cancel(runId, feedback: feedback, expect: expect, mayAct: mayAct, resolver: resolver));

  Future<void> _cancel(
    String runId, {
    String? feedback,
    WorkflowApprovalExpectation? expect,
    bool Function(RunOrigin)? mayAct,
    WorkflowApprovalResolver? resolver,
  }) async {
    var run = await _repository.getById(runId);
    final attributed = expect != null || resolver != null;
    if (run == null) {
      if (attributed) throw ArgumentError('Workflow run not found: $runId');
      return;
    }
    _requireWorkScope(run, mayAct);
    if (expect != null) _checkExpectation(run, expect);
    if (run.status.terminal) {
      if (attributed) {
        throw WorkflowApprovalRefused(
          _refusalForSettledRun(run),
          'Workflow run is already in a terminal state: ${run.status.name}',
        );
      }
      return;
    }

    final pendingApprovalStepId = run.contextJson['_approval.pending.stepId'] as String?;
    if (pendingApprovalStepId != null) {
      run = await _recordApprovalResolution(
        run: run,
        stepId: pendingApprovalStepId,
        approved: false,
        feedback: feedback,
        resolver: resolver,
      );
    }

    // Transition workflow to cancelled.
    final cancelled = await _repository.transitionStatus(
      runId,
      expectedStatus: run.status,
      status: WorkflowRunStatus.cancelled,
      completedAt: DateTime.now(),
    );
    if (cancelled == null) {
      final current = await _repository.getById(runId);
      if (current == null || current.status.terminal) return;
      throw StateError('Workflow status changed before cancel: $runId');
    }
    _cancelFlags[runId] = true;
    _fireStatusChanged(
      runId: runId,
      definitionName: run.definitionName,
      oldStatus: run.status,
      newStatus: WorkflowRunStatus.cancelled,
    );

    // Cancel all non-terminal child tasks.
    // Host-side wiring is responsible for reacting to running->cancelled task
    // transitions and terminating any active turn bound to the task session.
    final runTasks = await _taskService.listByWorkflowRunIds([runId]);
    final workflowTasks = runTasks.where((t) => t.status.canTransitionTo(TaskStatus.cancelled));
    for (final task in workflowTasks) {
      try {
        await _taskService.transition(task.id, TaskStatus.cancelled, trigger: 'workflow-cancel');
      } on StateError {
        // Task may have transitioned concurrently — best-effort.
      } catch (e) {
        _log.warning('Failed to cancel workflow task ${task.id}: $e');
      }
    }
    await _invokeWorkflowGitCleanup(cancelled);
  }

  /// Sends a gate that names a `revise` step back to it with [feedback], as a
  /// third resolution beside [resume] and [cancel].
  ///
  /// Under the same per-run section, [expect] and [resolver] as those, records
  /// `changes_requested`, the trimmed feedback and the incremented revision
  /// count in the update that consumes the interaction, then runs the revise
  /// step and everything after it. Every refusal throws
  /// [WorkflowApprovalRefused], changes nothing and leaves the nonce live.
  Future<WorkflowRun> requestChanges(
    String runId, {
    required String feedback,
    WorkflowApprovalExpectation? expect,
    bool Function(RunOrigin)? mayAct,
    WorkflowApprovalResolver? resolver,
  }) => _withRunLock(
    runId,
    () => _requestChanges(runId, feedback: feedback, expect: expect, mayAct: mayAct, resolver: resolver),
  );

  /// Throws [WorkflowApprovalRefused] unless [requestChanges] with [expect] would
  /// pass every check but the feedback's.
  Future<void> checkRequestChanges(
    String runId, {
    WorkflowApprovalExpectation? expect,
    bool Function(RunOrigin)? mayAct,
  }) => _withRunLock(runId, () async => _requireChangesOpen(await _requireRun(runId, mayAct: mayAct), expect));

  WorkflowRevisionState _requireChangesOpen(WorkflowRun run, WorkflowApprovalExpectation? expect) {
    _requireWorkContinuation(run, approvalResolution: true);
    if (expect != null) _checkExpectation(run, expect);
    final stepId = run.contextJson['_approval.pending.stepId'];
    if (run.status != WorkflowRunStatus.awaitingApproval || stepId is! String) {
      throw WorkflowApprovalRefused(
        _refusalForSettledRun(run),
        'Workflow run is not waiting at an approval (${run.status.name})',
      );
    }
    final revision = workflowRevisionState(run);
    if (revision == null) {
      throw WorkflowApprovalRefused(
        WorkflowApprovalRefusal.changesNotOffered,
        'Step $stepId does not offer request changes',
      );
    }
    if (!revision.isOpen) {
      throw WorkflowApprovalRefused(
        WorkflowApprovalRefusal.limitReached,
        'Step $stepId reached its limit of ${revision.max} revisions',
      );
    }
    return revision;
  }

  Future<WorkflowRun> _requestChanges(
    String runId, {
    required String feedback,
    WorkflowApprovalExpectation? expect,
    bool Function(RunOrigin)? mayAct,
    WorkflowApprovalResolver? resolver,
  }) async {
    final run = await _requireRun(runId, mayAct: mayAct);
    final revision = _requireChangesOpen(run, expect);
    final text = feedback.trim();
    if (text.isEmpty) {
      throw const WorkflowApprovalRefused(WorkflowApprovalRefusal.feedbackRequired, 'Feedback is required');
    }

    final stepId = run.contextJson['_approval.pending.stepId'] as String;
    final at = DateTime.now();
    final round = revision.count + 1;
    final row = _gateRow(
      run,
      stepId,
      ReviewFeedbackResolution.changesRequested,
      text: text,
      revision: round,
      resolver: resolver,
      at: at,
    );
    final definition = WorkflowDefinition.fromJson(run.definitionJson);
    _ensureTaskPersistenceAvailable(_persistencePorts, definition);
    await _rehydrateWorkflowWorktreeBinding(run);
    final reviseId = definition.steps.firstWhere((step) => step.id == stepId).revise!;
    final reviseIndex = definition.steps.indexWhere((step) => step.id == reviseId);

    final consumed = _consumedInteraction(run, stepId, resolver, at, approved: false, changesRequested: true);
    final context = await _loadResumeContext(run, null);
    final reviseKeys = [
      '$reviseId.status',
      '$reviseId.error',
      'step.$reviseId.outcome',
      'step.$reviseId.outcome.reason',
    ];
    reviseKeys.forEach(context.remove);
    final approvalEntries = {
      '$stepId.status': 'changes_requested',
      '$stepId.approval.status': 'changes_requested',
      '$stepId.approval.resolved_at': at.toIso8601String(),
      '$stepId.approval.feedback': text,
      '$stepId.approval.revision': round,
    };
    approvalEntries.forEach((key, value) => context[key] = value);

    final running = run.copyWith(
      status: WorkflowRunStatus.running,
      currentStepIndex: reviseIndex,
      errorMessage: null,
      contextJson: _snapshotContextJson(
        run.contextJson,
        context,
        removeFlatKeys: {'_approval.pending.stepId', '_approval.pending.stepIndex', ...reviseKeys},
        extraFlat: {
          ...approvalEntries,
          workflowRevisionContextKey: stepId,
          if (consumed != null) workflowApprovalInteractionContextKey: consumed.toJson(),
        },
      ),
      updatedAt: _monotonicUpdatedAt(run, at),
    );
    if (!await _commitResolution(run, running, row)) {
      throw StateError('Workflow status changed before request changes: $runId');
    }
    _clearApprovalTimeoutTimer(runId, stepId);
    await persistWorkflowContext(dataDir: _dataDir, runId: runId, context: context);
    _cancelFlags.remove(runId);

    _eventBus.fire(
      WorkflowApprovalResolvedEvent(
        runId: runId,
        stepId: stepId,
        approved: false,
        changesRequested: true,
        revision: round,
        maxRevisions: revision.max,
        timestamp: DateTime.now(),
      ),
    );
    _fireStatusChanged(
      runId: runId,
      definitionName: run.definitionName,
      oldStatus: run.status,
      newStatus: WorkflowRunStatus.running,
    );
    _spawnExecutor(running, definition, context, startFromStepIndex: reviseIndex);
    return running;
  }

  Future<WorkflowRun?> get(String runId) => _repository.getById(runId);

  /// Issues the one interaction a chat post may resolve [stepId] with, or
  /// returns `null` when [runId] is not pending at that step (an approval the
  /// policy auto-resolved included).
  ///
  /// An execution-surface post must supply the candidate it displays.
  /// A new issue replaces the run's earlier record.
  Future<WorkflowApprovalInteraction?> issueApprovalInteraction(
    String runId,
    String stepId, {
    String? executionSurfaceCandidate,
  }) => _withRunLock(runId, () async {
    final run = await _repository.getById(runId);
    if (run == null || !_isPendingAt(run, stepId)) return null;
    final hold = WorkflowExecutionSurfaceHold.read(run.contextJson);
    if (hold?.candidate != executionSurfaceCandidate) return null;
    final interaction = WorkflowApprovalInteraction.issue(stepId);
    await _storeInteraction(run, interaction);
    return interaction;
  });

  /// Binds the sent [post] to the interaction holding [nonce]. Returns `false`
  /// when that interaction was replaced or already resolved.
  Future<bool> bindApprovalPost(String runId, {required String nonce, required WorkflowApprovalPost post}) =>
      _withRunLock(runId, () async {
        final run = await _repository.getById(runId);
        final interaction = run == null ? null : WorkflowApprovalInteraction.of(run);
        if (run == null ||
            interaction == null ||
            interaction.isResolved ||
            !constantTimeEquals(interaction.nonce, nonce)) {
          return false;
        }
        await _storeInteraction(run, interaction.withPost(post));
        return true;
      });

  /// The run's interaction for [stepId] consumed by a resolution at [at], or `null` when it holds none for that step.
  WorkflowApprovalInteraction? _consumedInteraction(
    WorkflowRun run,
    String stepId,
    WorkflowApprovalResolver? resolver,
    DateTime at, {
    required bool approved,
    bool changesRequested = false,
  }) {
    final interaction = WorkflowApprovalInteraction.of(run);
    if (interaction == null || interaction.stepId != stepId) return null;
    return interaction.consumed(
      WorkflowApprovalResolution(
        approved: approved,
        changesRequested: changesRequested,
        source: resolver?.source,
        senderId: resolver?.identity.id,
        displayName: resolver?.identity.displayName,
        at: at,
      ),
    );
  }

  /// [at], or one microsecond past the run's last update when the clock has not advanced, so the
  /// compare-and-swap on `updatedAt` always sees a new value.
  DateTime _monotonicUpdatedAt(WorkflowRun run, DateTime at) =>
      at.isAfter(run.updatedAt) ? at : run.updatedAt.add(const Duration(microseconds: 1));

  bool _isPendingAt(WorkflowRun run, String stepId) =>
      (run.status == WorkflowRunStatus.awaitingApproval || run.status == WorkflowRunStatus.paused) &&
      run.contextJson['_approval.pending.stepId'] == stepId;

  Future<void> _storeInteraction(WorkflowRun run, WorkflowApprovalInteraction interaction) async {
    final updated = run.copyWith(
      contextJson: {...run.contextJson, workflowApprovalInteractionContextKey: interaction.toJson()},
      updatedAt: _monotonicUpdatedAt(run, DateTime.now()),
    );
    if (!await _repository.update(updated, expectedStatus: run.status, expectedUpdatedAt: run.updatedAt)) {
      throw StateError('Workflow status changed before approval interaction update: ${run.id}');
    }
  }

  void _checkExpectation(WorkflowRun run, WorkflowApprovalExpectation expect) {
    final interaction = WorkflowApprovalInteraction.of(run);
    final post = interaction?.post;
    if (interaction == null ||
        !constantTimeEquals(interaction.nonce, expect.nonce) ||
        interaction.stepId != expect.stepId ||
        post == null ||
        post.channelType != expect.channelType ||
        post.messageId != expect.messageId ||
        (expect.route != null && (!post.routeRecorded || post.route != expect.route))) {
      throw const WorkflowApprovalRefused(WorkflowApprovalRefusal.invalidNonce, 'Approval button is not valid');
    }
    if (interaction.isResolved) {
      throw const WorkflowApprovalRefused(WorkflowApprovalRefusal.alreadyResolved, 'Approval was already resolved');
    }
    if (!_isPendingAt(run, expect.stepId)) {
      throw WorkflowApprovalRefused(
        WorkflowApprovalRefusal.notPending,
        'Workflow run is not waiting at ${expect.stepId} (${run.status.name})',
      );
    }
  }

  WorkflowApprovalRefusal _refusalForSettledRun(WorkflowRun run) =>
      WorkflowApprovalInteraction.of(run)?.isResolved ?? false
      ? WorkflowApprovalRefusal.alreadyResolved
      : WorkflowApprovalRefusal.notPending;

  Future<T> _withRunLock<T>(String runId, Future<T> Function() body) {
    final previous = _runLocks[runId] ?? Future<void>.value();
    final result = previous.then((_) => body());
    late final Future<void> tail;
    tail = result.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
      if (identical(_runLocks[runId], tail)) _runLocks.remove(runId);
    });
    _runLocks[runId] = tail;
    return result;
  }

  Future<List<WorkflowRun>> list({WorkflowRunStatus? status, String? definitionName}) =>
      _repository.list(status: status, definitionName: definitionName);

  /// Detects and resumes incomplete workflow runs after server restart.
  ///
  /// Only resumes runs with status `running`. Paused runs require explicit user action.
  Future<void> recoverIncompleteRuns() async {
    final incompleteRuns = await _repository.list(status: WorkflowRunStatus.running);
    if (incompleteRuns.isNotEmpty) {
      _log.info('Found ${incompleteRuns.length} incomplete workflow run(s) — recovering...');

      for (final run in incompleteRuns) {
        try {
          await _recoverRun(run);
        } catch (e, st) {
          _log.severe('Failed to recover workflow run ${run.id}', e, st);
        }
      }
    }

    final heldRuns = [
      ...await _repository.list(status: WorkflowRunStatus.paused),
      ...await _repository.list(status: WorkflowRunStatus.awaitingApproval),
    ];
    for (final run in heldRuns) {
      try {
        await _rehydrateApprovalTimeout(run);
      } catch (e, st) {
        _log.severe('Failed to rehydrate approval timeout for workflow run ${run.id}', e, st);
      }
    }
  }

  /// Shuts down all active executors gracefully.
  Future<void> dispose() async {
    // Signal all active runs to stop.
    for (final runId in _activeExecutors.keys) {
      _cancelFlags[runId] = true;
    }

    // Cancel in-flight child tasks to unblock executors waiting on task completion.
    final activeRunIds = _activeExecutors.keys.toList(growable: false);
    final activeRunTasks = await _taskService.listByWorkflowRunIds(activeRunIds);
    for (final task in activeRunTasks) {
      if (!task.status.terminal && !_interruptedTaskIds.contains(task.id)) {
        var taskToCancel = task;
        if (task.status == TaskStatus.queued) {
          final promoted = await _promoteQueuedTaskForDispose(task);
          if (promoted == null) {
            continue;
          }
          taskToCancel = promoted;
        }

        if (!taskToCancel.status.canTransitionTo(TaskStatus.cancelled)) {
          continue;
        }
        try {
          await _taskService.transition(taskToCancel.id, TaskStatus.cancelled, trigger: 'dispose');
        } on StateError {
          final current = await _taskService.get(taskToCancel.id);
          if (current != null && !current.status.terminal) {
            _log.warning(
              'Failed to cancel task ${taskToCancel.id} during dispose: '
              'status changed concurrently to ${current.status.name}',
            );
          }
        } catch (e) {
          _log.warning('Failed to cancel task ${taskToCancel.id} during dispose: $e');
        }
      }
    }

    // Wait for active executors to finish.
    await Future.wait(_activeExecutors.values.expand((executors) => executors));
    await retryOwnedBashProcesses(_bashProcessOwner, PlatformCapabilities());
    _activeExecutors.clear();
    _cancelFlags.clear();
    for (final timer in _approvalTimeoutTimers.values) {
      timer.cancel();
    }
    _approvalTimeoutTimers.clear();
  }

  Future<Task?> _promoteQueuedTaskForDispose(Task task) async {
    var current = task;
    var attempts = 0;
    while (current.status == TaskStatus.queued) {
      if (attempts >= maxDisposePromotionAttempts) {
        _log.warning(
          'Abandoning queued-task promotion for ${current.id} during dispose after '
          '$attempts transition conflicts; attempting direct cancellation so shutdown can drain',
        );
        return current;
      }
      attempts++;
      try {
        return await _taskService.transition(current.id, TaskStatus.running, trigger: 'dispose');
      } catch (_) {
        final reread = await _taskService.get(current.id);
        if (reread == null || reread.status.terminal) {
          return null;
        }
        current = reread;
        if (current.status == TaskStatus.queued) {
          await Future<void>.delayed(Duration.zero);
        }
      }
    }
    return current;
  }

  WorkflowExecutionCursor? _resumeCursor(WorkflowRun run, WorkflowDefinition definition) {
    final cursor = run.executionCursor;
    if (cursor != null) {
      return cursor;
    }

    final loopId = run.contextJson['_loop.current.id'] as String?;
    if (loopId == null) return null;
    final iteration = (run.contextJson['_loop.current.iteration'] as num?)?.toInt() ?? 1;
    final loopStepId = run.contextJson['_loop.current.stepId'] as String?;
    final loop = definition.loops.where((candidate) => candidate.id == loopId).firstOrNull;
    if (loop == null) return null;
    final fallbackStepId = loopStepId ?? loop.steps.first;
    final stepIndex = definition.steps.indexWhere((step) => step.id == fallbackStepId);
    if (stepIndex < 0) return null;
    return WorkflowExecutionCursor.loop(loopId: loopId, stepIndex: stepIndex, iteration: iteration, stepId: loopStepId);
  }

  void _logResumeCursor(WorkflowRun run, WorkflowExecutionCursor? cursor, {required String action}) {
    if (cursor == null) return;
    switch (cursor.nodeType) {
      case WorkflowExecutionCursorNodeType.loop:
        _log.info(
          "$action workflow '${run.definitionName}' (${run.id}): "
          "loop '${cursor.nodeId}' at iteration ${cursor.iteration ?? 1}"
          "${cursor.stepId != null ? ', step ${cursor.stepId}' : ''}",
        );
      case WorkflowExecutionCursorNodeType.foreach:
        _log.info(
          "$action workflow '${run.definitionName}' (${run.id}): "
          "foreach step '${cursor.nodeId}' with ${cursor.completedIndices.length}/"
          '${cursor.totalItems ?? cursor.resultSlots.length} completed iteration(s)',
        );
    }
  }

  void _spawnExecutor(
    WorkflowRun run,
    WorkflowDefinition definition,
    WorkflowContext context, {
    int startFromStepIndex = 0,
    WorkflowExecutionCursor? startCursor,
  }) {
    final executor = WorkflowExecutor(
      workRefusal: _workRefusal,
      executionContext: StepExecutionContext(
        taskService: _taskService,
        eventBus: _eventBus,
        kvService: _kvService,
        repository: _repository,
        gateEvaluator: GateEvaluator(),
        contextExtractor: ContextExtractor(
          taskService: _taskService,
          messageService: _messageService,
          dataDir: _dataDir,
          workflowStepExecutionRepository: _persistencePorts?.workflowStepExecutionRepository,
          structuredOutputFallbackRecorder: _structuredOutputFallbackRecorder,
        ),
        turnAdapter: _turnAdapter,
        workflowGitPort: _gitContext?.gitPort,
        skillIntrospector: _skillIntrospector,
        providerAuthPreflight: _providerAuthPreflight,
        skillPreflightConfig: _skillPreflightConfig,
        taskRepository: _persistencePorts?.taskRepository,
        agentExecutionRepository: _persistencePorts?.agentExecutionRepository,
        workflowStepExecutionRepository: _persistencePorts?.workflowStepExecutionRepository,
        executionTransactor: _persistencePorts?.executionRepositoryTransactor,
        gateFeedback: _gateFeedback,
        projectService: _gitContext?.projectService,
        defaultWorkspaceRoot: _gitContext?.defaultWorkspaceRoot,
        bashProcessOwner: _bashProcessOwner,
      ),
      promptConfiguration: StepPromptConfiguration(),
      dataDir: _dataDir,
      roleDefaults: _roleDefaults,
      bashStepPolicy: BashStepPolicy(
        hostEnvironment: _hostEnvironment,
        envAllowlist: _bashStepEnvAllowlist ?? BashStepPolicy.defaultEnvAllowlist,
        extraStripPatterns: _bashStepExtraStripPatterns ?? const <String>[],
      ),
    );

    Future<void> executeFn() async {
      final repository = _repository;
      final externalStatus = repository is WorkflowRunChangeSource
          ? (repository as WorkflowRunChangeSource)
                .watchStatus(run.id)
                .listen(
                  (status) {
                    if (status != WorkflowRunStatus.paused && status != WorkflowRunStatus.cancelled) return;
                    _cancelFlags[run.id] = true;
                    _fireStatusChanged(
                      runId: run.id,
                      definitionName: run.definitionName,
                      oldStatus: WorkflowRunStatus.running,
                      newStatus: status,
                    );
                  },
                  onError: (Object error, StackTrace stackTrace) {
                    _cancelFlags[run.id] = true;
                    _log.severe('Cannot observe standalone workflow control for ${run.id}', error, stackTrace);
                  },
                )
          : null;
      try {
        await executor.execute(
          run,
          definition,
          context,
          startFromStepIndex: startFromStepIndex,
          startCursor: startCursor,
          isCancelled: () => _cancelFlags[run.id] ?? false,
        );
        final current = await _repository.getById(run.id);
        if (current != null && current.status == WorkflowRunStatus.awaitingApproval) {
          await _rehydrateApprovalTimeout(current);
        }
      } on WorkflowRunOwnershipLost catch (conflict) {
        _log.info('Workflow executor stopped after external control of ${conflict.runId}');
      } catch (e, st) {
        _log.severe("Workflow '${run.id}' executor failed unexpectedly", e, st);
        // Transition to failed so the run doesn't remain stuck in 'running'.
        try {
          final current = await _repository.getById(run.id);
          if (current != null && current.status == WorkflowRunStatus.running) {
            final failed = current.copyWith(
              status: WorkflowRunStatus.failed,
              errorMessage: await withKeptWorktrees(
                current,
                'Unexpected executor error: $e',
                turnAdapter: _turnAdapter,
              ),
              completedAt: DateTime.now(),
              updatedAt: DateTime.now(),
            );
            if (!await _repository.update(failed, expectedStatus: WorkflowRunStatus.running)) return;
            await _invokeWorkflowGitCleanup(failed);
            _fireStatusChanged(
              runId: run.id,
              definitionName: run.definitionName,
              oldStatus: current.status,
              newStatus: WorkflowRunStatus.failed,
              errorMessage: failed.errorMessage,
            );
          }
        } catch (persistError) {
          _log.severe("Failed to persist failed status for '${run.id}'", persistError);
        }
      } finally {
        await externalStatus?.cancel();
        executor.dispose();
      }
    }

    final executors = _activeExecutors.putIfAbsent(run.id, () => {});
    late final Future<void> future;
    future = executeFn().whenComplete(() {
      executors.remove(future);
      if (executors.isEmpty) _activeExecutors.remove(run.id);
    });
    executors.add(future);
  }

  Future<WorkflowRun> _requireRun(String runId, {bool Function(RunOrigin)? mayAct}) async {
    final run = await _repository.getById(runId);
    if (run == null) throw ArgumentError('Workflow run not found: $runId');
    _requireWorkScope(run, mayAct);
    return run;
  }

  void _requireWorkScope(WorkflowRun run, bool Function(RunOrigin)? mayAct) {
    if (mayAct?.call(run.origin) == false) throw ArgumentError('Workflow run not found: ${run.id}');
  }

  Future<void> _rehydrateWorkflowWorktreeBinding(WorkflowRun run) async {
    final bindings = run.workflowWorktrees.isNotEmpty
        ? run.workflowWorktrees
        : await _repository.getWorktreeBindings(run.id);
    for (final binding in bindings) {
      if (binding.workflowRunId != run.id) {
        throw StateError(
          'Workflow worktree binding run ID mismatch: '
          'persisted ${binding.workflowRunId}, requested ${run.id}',
        );
      }
    }
    final hydrate = _gitContext?.hydrateBinding;
    if (hydrate == null) return;
    for (final binding in bindings) {
      await hydrate(binding);
    }
  }

  String? _stepIdForRetry(WorkflowRun run, WorkflowDefinition definition, WorkflowExecutionCursor? executionCursor) {
    if (executionCursor?.stepId case final String stepId?) {
      return stepId;
    }
    if (run.contextJson['_parallel.failed.stepIds'] case final List<dynamic> failedIds when failedIds.isNotEmpty) {
      return failedIds.first as String;
    }
    final stepIndex = executionCursor?.stepIndex ?? run.currentStepIndex;
    if (stepIndex < 0 || stepIndex >= definition.steps.length) return null;
    return definition.steps[stepIndex].id;
  }

  Future<WorkflowRun> _recordApprovalResolution({
    required WorkflowRun run,
    required String stepId,
    required bool approved,
    String? feedback,
    WorkflowApprovalResolver? resolver,
  }) async {
    final resolvedTime = DateTime.now();
    final resolvedAt = resolvedTime.toIso8601String();
    final consumed = _consumedInteraction(run, stepId, resolver, resolvedTime, approved: approved);
    final stepStatus = approved ? 'accepted' : 'rejected';
    final approvalStatus = approved ? 'approved' : 'rejected';
    final context = await _loadResumeContext(run, null);
    final row = _gateRow(
      run,
      stepId,
      approved ? ReviewFeedbackResolution.approved : ReviewFeedbackResolution.rejected,
      text: feedback,
      revision: workflowGateRevision(context, stepId),
      resolver: resolver,
      at: resolvedTime,
    );
    final executionHold = WorkflowExecutionSurfaceHold.read(run.contextJson);
    // An execution-surface hold reviews Git delivery after the step settled;
    // the step keeps its own status.
    if (executionHold == null) context['$stepId.status'] = stepStatus;
    context['$stepId.approval.status'] = approvalStatus;
    context['$stepId.approval.resolved_at'] = resolvedAt;
    if (!approved && feedback != null) {
      context['$stepId.approval.feedback'] = feedback;
    }
    final updatedContext = _snapshotContextJson(
      run.contextJson,
      context,
      removeFlatKeys: {
        '_approval.pending.stepId',
        '_approval.pending.stepIndex',
        if (executionHold != null) workflowExecutionSurfaceHoldKey,
      },
      extraFlat: {
        if (executionHold == null) '$stepId.status': stepStatus,
        '$stepId.approval.status': approvalStatus,
        '$stepId.approval.resolved_at': resolvedAt,
        if (!approved) '$stepId.approval.feedback': ?feedback,
        if (consumed != null) workflowApprovalInteractionContextKey: consumed.toJson(),
        if (approved && executionHold != null) workflowApprovedCandidateKey: executionHold.candidate,
      },
    );
    final updatedRun = run.copyWith(contextJson: updatedContext, updatedAt: _monotonicUpdatedAt(run, DateTime.now()));
    if (!await _commitResolution(run, updatedRun, row)) {
      throw StateError('Workflow status changed before approval resolution: ${run.id}');
    }
    _clearApprovalTimeoutTimer(run.id, stepId);
    await persistWorkflowContext(dataDir: _dataDir, runId: run.id, context: context);
    _eventBus.fire(
      WorkflowApprovalResolvedEvent(
        runId: run.id,
        stepId: stepId,
        approved: approved,
        feedback: feedback,
        timestamp: DateTime.now(),
      ),
    );
    return updatedRun;
  }

  /// The feedback row recording [resolver]'s [resolution] of gate [stepId], or `null` where this service keeps no
  /// feedback store.
  ///
  /// Where it keeps one, a resolution without its resolver is refused here, before any write.
  ReviewFeedback? _gateRow(
    WorkflowRun run,
    String stepId,
    ReviewFeedbackResolution resolution, {
    String? text,
    required int? revision,
    required WorkflowApprovalResolver? resolver,
    required DateTime at,
  }) {
    if (_gateFeedback == null) return null;
    if (resolver == null) {
      throw StateError('A gate resolution needs its resolver where gate feedback is recorded: ${run.id}');
    }
    return workflowGateFeedback(
      run,
      stepId,
      resolution,
      text: text,
      revision: revision,
      resolver: resolver.identity,
      at: at,
    );
  }

  /// Writes [updated] over [run] if [run] is still current, with [row] in the same transaction when given.
  Future<bool> _commitResolution(WorkflowRun run, WorkflowRun updated, ReviewFeedback? row) {
    Future<bool> update() => _repository.update(updated, expectedStatus: run.status, expectedUpdatedAt: run.updatedAt);
    return row == null ? update() : _gateFeedback!.commit(row, update);
  }

  Future<void> _invokeWorkflowGitCleanup(WorkflowRun run) async {
    final preserveWorktrees = !workflowCleanupEnabledForRun(run, _log);
    try {
      await cleanupWorkflowGit(run: run, turnAdapter: _turnAdapter, preserveWorktrees: preserveWorktrees);
    } catch (e, st) {
      _log.warning("Workflow '${run.id}' cleanup callback failed", e, st);
    }
  }

  Future<WorkflowContext?> _loadContext(String runId) async {
    final file = File(workflowRunContextJson(dataDir: _dataDir, runId: runId));
    if (!file.existsSync()) return null;
    try {
      final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      return WorkflowContext.fromJson(json);
    } catch (e) {
      _log.warning('Failed to load context for workflow $runId: $e');
      return null;
    }
  }

  Future<WorkflowContext> _loadResumeContext(WorkflowRun run, WorkflowExecutionCursor? executionCursor) async {
    if (executionCursor != null || run.contextJson['data'] is Map) {
      return WorkflowContext.fromJson(run.contextJson);
    }
    return await _loadContext(run.id) ?? WorkflowContext.fromJson(run.contextJson);
  }

  void _fireStatusChanged({
    required String runId,
    required String definitionName,
    required WorkflowRunStatus oldStatus,
    required WorkflowRunStatus newStatus,
    String? errorMessage,
  }) {
    _eventBus.fire(
      WorkflowRunStatusChangedEvent(
        runId: runId,
        definitionName: definitionName,
        oldStatus: oldStatus,
        newStatus: newStatus,
        errorMessage: errorMessage,
        timestamp: DateTime.now(),
      ),
    );
  }

  /// Applies inline mode by overriding the git strategy to run on the current
  /// branch: no workflow-owned integration branch and an `inline` worktree.
  ///
  /// Discards the base strategy's `promotion`/`publish`/`cleanup`/`mergeResolve`
  /// — all no-ops without an integration branch — matching what hand-authored
  /// `*-inline` workflow variants already omit.
  WorkflowDefinition _applyInlineMode(WorkflowDefinition definition) {
    return definition.copyWith(
      gitStrategy: const WorkflowGitStrategy(
        integrationBranch: false,
        worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.inline),
      ),
    );
  }

  Future<void> _rehydrateApprovalTimeout(WorkflowRun run) async {
    final pendingApprovalStepId = run.contextJson['_approval.pending.stepId'] as String?;
    if (pendingApprovalStepId == null) return;

    final deadlineRaw = run.contextJson['$pendingApprovalStepId.approval.timeout_deadline'] as String?;
    if (deadlineRaw == null) return;
    final deadline = DateTime.tryParse(deadlineRaw);
    if (deadline == null) return;

    if (!deadline.isAfter(DateTime.now())) {
      await _expireApprovalTimeout(run, pendingApprovalStepId);
      return;
    }

    _scheduleApprovalTimeout(run.id, pendingApprovalStepId, deadline);
  }

  void _scheduleApprovalTimeout(String runId, String stepId, DateTime deadline) {
    final key = '$runId:$stepId';
    _approvalTimeoutTimers[key]?.cancel();
    _approvalTimeoutTimers[key] = Timer(deadline.difference(DateTime.now()), () async {
      _approvalTimeoutTimers.remove(key);
      final run = await _repository.getById(runId);
      if (run == null) return;
      await _expireApprovalTimeout(run, stepId);
    });
  }

  void _clearApprovalTimeoutTimer(String runId, String stepId) {
    final key = '$runId:$stepId';
    _approvalTimeoutTimers.remove(key)?.cancel();
  }

  Future<void> _expireApprovalTimeout(WorkflowRun staleRun, String stepId) => _withRunLock(staleRun.id, () async {
    final run = await _repository.getById(staleRun.id);
    if (run != null) await _expireApprovalTimeoutLocked(run, stepId);
  });

  Future<void> _expireApprovalTimeoutLocked(WorkflowRun run, String stepId) async {
    if (run.status != WorkflowRunStatus.awaitingApproval && run.status != WorkflowRunStatus.paused) return;
    if (run.contextJson['_approval.pending.stepId'] != stepId) return;

    _clearApprovalTimeoutTimer(run.id, stepId);
    final context = await _loadContext(run.id) ?? WorkflowContext.fromJson(run.contextJson);
    context['$stepId.status'] = 'cancelled';
    context['$stepId.approval.status'] = 'timed_out';
    context['$stepId.approval.cancel_reason'] = 'timeout';
    await persistWorkflowContext(dataDir: _dataDir, runId: run.id, context: context);

    final cancelled = run.copyWith(
      status: WorkflowRunStatus.cancelled,
      completedAt: DateTime.now(),
      errorMessage: null,
      updatedAt: DateTime.now(),
      contextJson: _snapshotContextJson(
        run.contextJson,
        context,
        removeFlatKeys: const {'_approval.pending.stepId', '_approval.pending.stepIndex'},
        extraFlat: {
          '$stepId.status': 'cancelled',
          '$stepId.approval.status': 'timed_out',
          '$stepId.approval.cancel_reason': 'timeout',
        },
      ),
    );
    if (!await _repository.update(cancelled, expectedStatus: run.status)) return;
    await _invokeWorkflowGitCleanup(cancelled);
    _fireStatusChanged(
      runId: run.id,
      definitionName: run.definitionName,
      oldStatus: run.status,
      newStatus: WorkflowRunStatus.cancelled,
      errorMessage: 'approval timeout: $stepId',
    );
  }

  Map<String, dynamic> _snapshotContextJson(
    Map<String, dynamic> existing,
    WorkflowContext context, {
    Set<String> removeFlatKeys = const {},
    Map<String, dynamic> extraFlat = const {},
  }) {
    return {
      for (final entry in existing.entries)
        if (entry.key != 'data' && entry.key != 'variables' && !removeFlatKeys.contains(entry.key))
          entry.key: entry.value,
      ...context.toJson(),
      ...extraFlat,
    };
  }
}

void _ensureTaskPersistenceAvailable(WorkflowPersistencePorts? persistencePorts, WorkflowDefinition definition) {
  if (persistencePorts != null || !definition.steps.any((step) => step.taskType == WorkflowTaskType.agent)) return;
  _throwLifecycleOnlyAgentWorkflowError();
}

Never _throwLifecycleOnlyAgentWorkflowError() => throw StateError(
  'WorkflowService.lifecycleOnly cannot execute workflows with agent steps; '
  'construct WorkflowService with WorkflowPersistencePorts for task-spawning workflows.',
);
