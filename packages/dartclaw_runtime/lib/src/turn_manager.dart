import 'dart:async';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' as core;
import 'package:dartclaw_core/dartclaw_core.dart'
    hide TurnManager, TurnRunner, TurnOutcome, TurnStatus, BusyTurnException;
import 'package:logging/logging.dart';

import 'behavior/behavior_file_service.dart';
import 'behavior/self_improvement_service.dart';
import 'concurrency/session_lock_manager.dart';
import 'concurrency/session_mutation_coordinator.dart';
import 'context/context_monitor.dart';
import 'conversation/session_findings.dart';
import 'scheduling/dreaming_policy.dart';
import 'execution_coordinator.dart';
import 'execution_policy_resolver.dart';
import 'observability/usage_tracker.dart';
import 'runtime_context_telemetry.dart';
import 'session/session_reset_service.dart';
import 'runtime_tool_history.dart';
import 'turn_runner.dart';
import 'turn_wait_status.dart';

// ---------------------------------------------------------------------------
// Data types (re-exported from dartclaw_core for local convenience)
// ---------------------------------------------------------------------------

typedef TurnStatus = core.TurnStatus;
typedef TurnOutcome = core.TurnOutcome;
typedef BusyTurnException = core.BusyTurnException;

ConversationState presentContextTelemetry(ConversationState snapshot, String sessionId, TurnManager? turns) {
  final contextId = snapshot.telemetry?.contextId;
  return contextId != null && turns?._hasLiveContext(sessionId, contextId) == true
      ? snapshot
      : snapshot.presentHistoricalTelemetry();
}

final class ResolvedConversationDestination {
  final String provider;
  final String? securityProfile;
  final ExecutionMode executionMode;
  final AgentWorkspace? workspace;

  const new({
    required this.provider,
    required this.securityProfile,
    required this.executionMode,
    required this.workspace,
  });
}

/// Metadata for an in-flight agent turn.
class TurnContext {
  final String turnId;
  final String sessionId;
  final String agentName;
  final DateTime startedAt;
  String? admittedRequestId;
  int? admittedLifetime;
  final String? taskId;

  /// Optional wall-clock override for this provider turn.
  final Duration? turnTimeout;

  /// Optional working directory override for this turn (e.g. worktree path).
  final String? directory;

  /// Optional per-turn model override for task execution.
  final String? model;

  /// Optional per-turn reasoning effort override.
  final String? effort;

  /// Authoritative system prompt for this turn when non-empty.
  final String? systemPromptOverride;

  /// Optional hard cap on the number of harness turns for this request.
  final int? maxTurns;

  /// Optional provider-enforced output schema for this turn.
  final Map<String, dynamic>? outputSchema;

  /// Optional provider-native session identity to resume.
  final String? providerSessionId;

  /// Whether the provider should mint a durably resumable session.
  final bool requestProviderSessionResume;

  /// Optional task-scoped behavior service override.
  ///
  /// When set, this behavior service is used for system prompt composition
  /// instead of the shared [TurnRunner._behavior] instance. Used by
  /// [TaskExecutor] to read project-specific CLAUDE.md and AGENTS.md files.
  final BehaviorFileService? behaviorOverride;

  /// Prompt scope controlling which workspace behavior files are included.
  ///
  /// Null is fail-closed and receives restricted prompt treatment.
  final PromptScope? promptScope;

  /// Whether this turn may include a fresh onboarding section.
  final bool isHumanInput;

  /// Optional tool allowlist enforced only for this active turn.
  final List<String>? allowedTools;

  /// Whether this active turn should be evaluated as read-only.
  final bool readOnly;

  /// Channel this turn arrived on, composed into a primary-scope prompt.
  final TurnOrigin? origin;

  /// Host-built record of where this turn came from, for MCP tools that opt in to it.
  final TurnProvenance? provenance;

  new({
    required this.turnId,
    required this.sessionId,
    this.agentName = 'main',
    required this.startedAt,
    this.taskId,
    this.turnTimeout,
    this.directory,
    this.model,
    this.effort,
    this.systemPromptOverride,
    this.maxTurns,
    this.outputSchema,
    this.providerSessionId,
    this.requestProviderSessionResume = false,
    this.behaviorOverride,
    this.promptScope,
    this.isHumanInput = false,
    this.allowedTools,
    this.readOnly = false,
    this.origin,
    this.provenance,
  });
}

/// Thrown instead of reserving a turn once [TurnManager.closeAdmission] has run.
final class TurnAdmissionClosedException implements Exception {
  @override
  String toString() => 'TurnAdmissionClosedException: the server is shutting down';
}

// ---------------------------------------------------------------------------
// TurnManager
// ---------------------------------------------------------------------------

/// Manages agent turn lifecycle: start, stream, cancel, and drain.
///
/// Routes interactive and provider-pinned sessions through one execution authority.
class TurnManager implements core.TurnManager {
  static final _log = Logger('TurnManager');

  final ExecutionCoordinator _executions;
  final TurnLimitsConfig _turnLimits;
  final SessionService? _sessions;
  final ExecutionPolicyResolver? _policyResolver;
  final AgentDefinitionResolver? _agentDefinitions;
  late final TurnRunner _primary = _executions.primary!;
  final Map<String, TurnRunner> _reservedTurnRunners = {};
  final Map<String, ExecutionLease> _reservedTurnLeases = {};
  final Map<String, String> _contextProviderOverrides = {};
  bool _admissionClosed = false;

  // Same-session reservations run one at a time in arrival order: every await
  // before the session lock (session read, governance checks, rate-limit wait)
  // is a gap in which a later caller can reach the lock first.
  final _sessionReservations = SessionMutationCoordinator();

  /// Composes a single primary harness for SDK and test hosts.
  ///
  /// [executionPolicy] must describe where [worker] actually runs: it is the
  /// runner's reported placement, its worker-reuse identity, and the predicate
  /// that keeps container-backed runners out of the reuse cache. It defaults to
  /// host execution because that is what an SDK host composes unless it wired a
  /// containerized harness itself.
  new({
    required MessageService messages,
    required AgentHarness worker,
    required BehaviorFileService behavior,
    MemoryFileService? memoryFile,
    SessionService? sessions,
    KvService? kv,
    GuardChain? guardChain,
    TaskToolFilterGuard? taskToolFilterGuard,
    SessionLockManager? lockManager,
    SessionResetService? resetService,
    ContextMonitor? contextMonitor,
    MessageRedactor? redactor,
    SelfImprovementService? selfImprovement,
    UsageTracker? usageTracker,
    EventBus? eventBus,
    required TurnLimitsConfig turnLimits,
    Duration outcomeTtl = const Duration(seconds: 30),
    ExecutionPolicy executionPolicy = const ExecutionPolicy.host(),
    AgentDefinitionResolver? agentDefinitions,
  }) : this.fromCoordinator(
         coordinator: _singleHarnessCoordinator(
           messages: messages,
           worker: worker,
           behavior: behavior,
           memoryFile: memoryFile,
           sessions: sessions,
           kv: kv,
           guardChain: guardChain,
           taskToolFilterGuard: taskToolFilterGuard,
           lockManager: lockManager,
           resetService: resetService,
           contextMonitor: contextMonitor,
           redactor: redactor,
           selfImprovement: selfImprovement,
           usageTracker: usageTracker,
           eventBus: eventBus,
           turnLimits: turnLimits,
           outcomeTtl: outcomeTtl,
           executionPolicy: executionPolicy,
         ),
         sessions: sessions,
         turnLimits: turnLimits,
         agentDefinitions: agentDefinitions,
       );

  /// [agentDefinitions] resolves a pinned agent id at turn time. It must be the
  /// deployment's live resolver ([LogicalAgentSessionService.agentDefinition]),
  /// not a configured-agent snapshot: a snapshot cannot see an internal one-shot
  /// agent, and the turn it reserves would be refused as unknown.
  new fromCoordinator({
    required ExecutionCoordinator coordinator,
    required TurnLimitsConfig turnLimits,
    SessionService? sessions,
    ExecutionPolicyResolver? policyResolver,
    AgentDefinitionResolver? agentDefinitions,
  }) : _executions = coordinator,
       _turnLimits = turnLimits,
       _sessions = sessions,
       _policyResolver = policyResolver,
       _agentDefinitions = agentDefinitions;

  // ---------------------------------------------------------------------------
  // Public API
  // ---------------------------------------------------------------------------

  ExecutionCoordinator get executions => _executions;

  /// Dispatches a bounded handoff using the conversation's selected provider and placement.
  Future<FindingsExtraction> extractSessionFindings(
    Session source,
    ConversationState state,
    String input,
    TurnProvenance? provenance,
    Future<bool> Function() stillAllowed, {
    Duration deadline = const Duration(seconds: 15),
    int outputTokens = 1536,
    double? spendLimit,
    void Function()? onDispatch,
    Future<void>? cancellation,
  }) async {
    if (_admissionClosed || _executions.primary == null) return const FindingsExtraction(unavailable: true);
    final context = state.nextContext ?? state.currentContext;
    if (source.workspace != null) resolveConversationDestination(source);
    final provider = (provenance == null ? context?.provider : null) ?? source.provider ?? _primary.providerId;
    try {
      final result = await runIsolatedEvidenceTurn(
        executions: _executions,
        source: source,
        provider: provider,
        policy: await _sessionExecutionPolicy(source),
        agentName: source.workspace?.agentId,
        provenance: provenance,
        directory: source.workspace?.directory,
        model: spendLimit != null ? dreamingClaudeModel : (provenance == null ? context?.model : null),
        effort: provenance == null ? context?.effort : null,
        purpose: spendLimit == null ? 'session-summary' : dreamingJobId,
        input: input,
        prompt: sessionFindingsPrompt,
        schema: sessionFindingsSchema,
        stillAllowed: () async => !_admissionClosed && await stillAllowed() && !_admissionClosed,
        deadline: deadline,
        outputTokens: outputTokens,
        spendLimit: spendLimit,
        onDispatch: onDispatch,
        cancellation: cancellation,
      );
      return FindingsExtraction(
        payload: result.payload,
        result: result.result,
        unavailable: switch (result.status) {
          IsolatedEvidenceStatus.unavailable ||
          IsolatedEvidenceStatus.changed ||
          IsolatedEvidenceStatus.capacity ||
          IsolatedEvidenceStatus.timeout ||
          IsolatedEvidenceStatus.cancelled ||
          IsolatedEvidenceStatus.budget => true,
          _ => false,
        },
      );
    } on StateError {
      return const FindingsExtraction(unavailable: true);
    }
  }

  /// Refuses every later reservation and turn start with a [TurnAdmissionClosedException].
  ///
  /// A turn reserved before this call stays in [activeSessionIds], so one sweep over them after this call misses
  /// nothing. Work leased through [ExecutionCoordinator] directly (task and workflow steps) is not gated here; the
  /// task runtime's own shutdown owns it.
  void closeAdmission() => _admissionClosed = true;

  void _requireAdmissionOpen() {
    if (_admissionClosed) throw TurnAdmissionClosedException();
  }

  void setContextTelemetryObserver(RuntimeContextTelemetryObserved? observer) {
    _executions.setContextTelemetryObserver(observer);
  }

  bool _hasLiveContext(String sessionId, String? contextId) =>
      executions.runners.any((runner) => runner.hasLiveContext(sessionId, contextId));

  /// Turn budgets enforced by every runner managed by this composition.
  TurnLimitsConfig get turnLimits => _turnLimits;

  /// Number of runners currently available to accept a new task.
  @override
  int get availableRunnerCount => _executions.snapshot.availableWorkers;

  @override
  Iterable<String> get activeSessionIds sync* {
    for (final runner in _executions.runners) {
      yield* runner.activeSessionIds;
    }
  }

  @override
  bool isActive(String sessionId) => _executions.runners.any((runner) => runner.isActive(sessionId));

  @override
  String? activeTurnId(String sessionId) {
    for (final runner in _executions.runners) {
      final turnId = runner.activeTurnId(sessionId);
      if (turnId != null) return turnId;
    }
    return null;
  }

  @override
  bool isActiveTurn(String sessionId, String turnId) =>
      _executions.runners.any((runner) => runner.isActiveTurn(sessionId, turnId));

  @override
  TurnOutcome? recentOutcome(String sessionId, String turnId) {
    final retained = _executions.recentOutcome(sessionId, turnId);
    if (retained != null) return retained;
    for (final runner in _executions.runners) {
      final outcome = runner.recentOutcome(sessionId, turnId);
      if (outcome != null) return outcome;
    }
    return null;
  }

  void setToolApprovalObservers({
    required RuntimeToolApprovalRequested? requested,
    required RuntimeToolApprovalClosed? closed,
  }) {
    _executions.setToolApprovalObservers(requested: requested, closed: closed);
  }

  void setToolHistoryObserver(RuntimeToolHistoryObserved? observer) {
    _executions.setToolHistoryObserver(observer);
  }

  ResolvedConversationDestination resolveConversationDestination(Session source) {
    final pinned = source.workspace;
    if (pinned == null) {
      return ResolvedConversationDestination(
        provider: _primary.providerId,
        securityProfile: _primary.executionPolicy.containerProfile,
        executionMode: _primary.executionPolicy.mode,
        workspace: null,
      );
    }
    final definition = _agentDefinitions?.call(pinned.agentId);
    if (definition == null) {
      throw StateError(
        'Session "${source.id}" belongs to unknown agent "${pinned.agentId}". Create a new conversation.',
      );
    }
    definition.requireWorkspaceAvailable();
    AgentWorkspace.requireCurrent(
      sessionId: source.id,
      agentId: pinned.agentId,
      pinned: pinned,
      configured: definition.workspace,
    );
    final provider = definition.provider?.trim().isNotEmpty == true
        ? ProviderIdentity.normalize(definition.provider!)
        : _primary.providerId;
    final policy = _policyResolver?.resolveForAgent(definition) ?? _primary.executionPolicy;
    return ResolvedConversationDestination(
      provider: provider,
      securityProfile: policy.containerProfile,
      executionMode: policy.mode,
      workspace: definition.workspace,
    );
  }

  Future<void> resolveToolApproval({
    required String sessionId,
    required String turnId,
    required String requestId,
    required bool approved,
  }) async {
    final runner = _activeRunner(sessionId, turnId);
    if (runner == null) throw StateError('Approval turn is no longer active');
    await runner.resolveToolApproval(turnId: turnId, requestId: requestId, approved: approved);
  }

  bool canResolveToolApproval({required String sessionId, required String turnId, required String requestId}) {
    final runner = _activeRunner(sessionId, turnId);
    return runner?.canResolveToolApproval(turnId: turnId, requestId: requestId) ?? false;
  }

  /// The harness running [turnId] of [sessionId], whichever lane leased it; null once the turn is no longer active.
  ///
  /// A runner runs one turn at a time, so its harness's events during the turn are that turn's events.
  AgentHarness? harnessForTurn(String sessionId, String turnId) => _activeRunner(sessionId, turnId)?.harness;

  TurnRunner? _activeRunner(String sessionId, String turnId) =>
      _executions.runners.where((candidate) => candidate.isActiveTurn(sessionId, turnId)).firstOrNull;

  @override
  Future<String> reserveTurn(
    String sessionId, {
    String agentName = 'main',
    String? directory,
    String? model,
    String? effort,
    String? systemPromptOverride,
    ExecutionPolicy? workerPolicy,
    int? maxTurns,
    Map<String, dynamic>? outputSchema,
    bool outputSchemaWhenSupported = false,
    String? providerSessionId,
    bool requestProviderSessionResume = false,
    String? taskId,
    Duration? turnTimeout,
    bool isHumanInput = false,
    BehaviorFileService? behaviorOverride,
    PromptScope? promptScope,
    List<String>? allowedTools,
    bool readOnly = false,
    TurnOrigin? origin,
    TurnProvenance? provenance,
  }) => _reserveTurn(
    sessionId,
    providerOverride: _contextProviderOverrides[sessionId],
    agentName: agentName,
    directory: directory,
    model: model,
    effort: effort,
    systemPromptOverride: systemPromptOverride,
    workerPolicy: workerPolicy,
    maxTurns: maxTurns,
    outputSchema: outputSchema,
    outputSchemaWhenSupported: outputSchemaWhenSupported,
    providerSessionId: providerSessionId,
    requestProviderSessionResume: requestProviderSessionResume,
    taskId: taskId,
    turnTimeout: turnTimeout,
    isHumanInput: isHumanInput,
    behaviorOverride: behaviorOverride,
    promptScope: promptScope,
    allowedTools: allowedTools,
    readOnly: readOnly,
    origin: origin,
    provenance: provenance,
  );

  /// Reserves an ordinary conversation turn against its admitted provider snapshot.
  Future<String> reserveContextTurn(
    String sessionId, {
    required String provider,
    required String directory,
    String? model,
    String? effort,
    required PromptScope promptScope,
    required TurnOrigin origin,
    required TurnProvenance provenance,
  }) async {
    _contextProviderOverrides[sessionId] = provider;
    try {
      return await reserveTurn(
        sessionId,
        directory: directory,
        model: model,
        effort: effort,
        isHumanInput: true,
        promptScope: promptScope,
        origin: origin,
        provenance: provenance,
      );
    } finally {
      _contextProviderOverrides.remove(sessionId);
    }
  }

  Future<String> _reserveTurn(
    String sessionId, {
    String? providerOverride,
    String agentName = 'main',
    String? directory,
    String? model,
    String? effort,
    String? systemPromptOverride,
    ExecutionPolicy? workerPolicy,
    int? maxTurns,
    Map<String, dynamic>? outputSchema,
    bool outputSchemaWhenSupported = false,
    String? providerSessionId,
    bool requestProviderSessionResume = false,
    String? taskId,
    Duration? turnTimeout,
    bool isHumanInput = false,
    BehaviorFileService? behaviorOverride,
    PromptScope? promptScope,
    List<String>? allowedTools,
    bool readOnly = false,
    TurnOrigin? origin,
    TurnProvenance? provenance,
  }) async {
    final reservation = await _sessionReservations.run(
      sessionId,
      () => _reserveExecutionForSession(
        sessionId,
        workerPolicy: workerPolicy,
        taskId: taskId,
        isHumanInput: isHumanInput,
        agentName: agentName,
        directory: directory,
        allowedTools: allowedTools,
        providerOverride: providerOverride,
        provenance: provenance,
      ),
    );
    final lease = reservation.lease;
    final runner = lease.runner;
    final effectiveAgentName = reservation.agentName;
    try {
      // Re-checked after the lease wait, with no await before the runner records the turn: admission closing during
      // the wait must not produce a turn the closer's sweep has already passed.
      _requireAdmissionOpen();
      final turnId = await runner.reserveAdmittedTurn(
        sessionId,
        agentName: effectiveAgentName,
        directory: directory ?? reservation.workspace?.directory,
        model: model,
        effort: effort,
        systemPromptOverride: systemPromptOverride,
        maxTurns: maxTurns,
        outputSchema: outputSchema,
        outputSchemaWhenSupported: outputSchemaWhenSupported,
        providerSessionId: providerSessionId,
        requestProviderSessionResume: requestProviderSessionResume,
        taskId: taskId,
        turnTimeout: turnTimeout,
        isHumanInput: isHumanInput,
        behaviorOverride: behaviorOverride,
        promptScope: promptScope,
        allowedTools: allowedTools,
        readOnly: readOnly,
        origin: origin,
        provenance: provenance,
      );
      _reservedTurnRunners[turnId] = runner;
      _reservedTurnLeases[turnId] = lease;
      return turnId;
    } catch (_) {
      await lease.release();
      rethrow;
    }
  }

  @override
  void executeTurn(
    String sessionId,
    String turnId,
    List<Map<String, dynamic>> messages, {
    String? source,
    String agentName = 'main',
    core.LogicalAgentResponseCheck? checkResponse,
  }) {
    final runner = _reservedTurnRunners[turnId] ?? _primary;
    runner.executeTurn(sessionId, turnId, messages, source: source, agentName: agentName, checkResponse: checkResponse);
    unawaited(
      runner.waitForExecutionSettled(sessionId, turnId).whenComplete(() => _releaseReservedTurn(turnId)).catchError((
        Object error,
        StackTrace stackTrace,
      ) {
        _log.warning('Turn execution settlement failed', error, stackTrace);
      }),
    );
  }

  @override
  void releaseTurn(String sessionId, String turnId) {
    final runner = _reservedTurnRunners[turnId] ?? _primary;
    runner.releaseTurn(sessionId, turnId);
    unawaited(_releaseReservedTurn(turnId));
  }

  Future<void> _releaseReservedTurn(String turnId) async {
    try {
      await _reservedTurnLeases[turnId]?.release();
    } finally {
      _reservedTurnLeases.remove(turnId);
      _reservedTurnRunners.remove(turnId);
    }
  }

  @override
  Future<void> resetSessionContinuity(String sessionId) async {
    if (isActive(sessionId)) {
      throw BusyTurnException('Cannot reset: turn in progress', isSameSession: true);
    }
    await _executions.resetSessionContinuity(sessionId);
  }

  /// Clears continuity for a completed provider-pinned session without touching the primary caller.
  Future<void> resetProviderSessionContinuity(String sessionId) async {
    if (isActive(sessionId)) {
      throw BusyTurnException('Cannot reset: turn in progress', isSameSession: true);
    }
    await _executions.resetSessionContinuity(sessionId, workersOnly: true);
  }

  /// Completes when the global turn cap has room for another session.
  ///
  /// Reserves nothing: a caller deferred by a global-cap [BusyTurnException]
  /// re-attempts admission and may have to wait again.
  Future<void> whenAdmissionCapacityAvailable() => _executions.whenAdmissionCapacityAvailable();

  /// Releases the idle provider authority retained for a temporary session.
  Future<void> releaseTemporarySession(String sessionId) async {
    if (isActive(sessionId)) {
      throw BusyTurnException('Cannot end temporary session while its turn is running', isSameSession: true);
    }
    final pending = _reservedTurnLeases.entries.where((entry) => entry.value.request.sessionId == sessionId).toList();
    for (final entry in pending) {
      await _reservedTurnRunners[entry.key]?.waitForExecutionSettled(sessionId, entry.key);
      await entry.value.release();
    }
    await _executions.releaseTemporarySession(sessionId);
  }

  @override
  Future<String> startTurn(
    String sessionId,
    List<Map<String, dynamic>> messages, {
    String? source,
    String agentName = 'main',
    String? model,
    String? effort,
    String? systemPromptOverride,
    int? maxTurns,
    Map<String, dynamic>? outputSchema,
    bool outputSchemaWhenSupported = false,
    String? providerSessionId,
    bool requestProviderSessionResume = false,
    String? taskId,
    Duration? turnTimeout,
    bool isHumanInput = false,
    List<String>? allowedTools,
    bool readOnly = false,
    PromptScope? promptScope,
    TurnOrigin? origin,
    TurnProvenance? provenance,
  }) async {
    final turnId = await reserveTurn(
      sessionId,
      agentName: agentName,
      model: model,
      effort: effort,
      systemPromptOverride: systemPromptOverride,
      maxTurns: maxTurns,
      outputSchema: outputSchema,
      outputSchemaWhenSupported: outputSchemaWhenSupported,
      providerSessionId: providerSessionId,
      requestProviderSessionResume: requestProviderSessionResume,
      taskId: taskId,
      turnTimeout: turnTimeout,
      isHumanInput: isHumanInput,
      allowedTools: allowedTools,
      readOnly: readOnly,
      promptScope: promptScope,
      origin: origin,
      provenance: provenance,
    );
    return executeReservedTurn(this, sessionId, turnId, messages, source: source, agentName: agentName);
  }

  @override
  Future<void> cancelTurn(String sessionId) async {
    for (final runner in _executions.runners) {
      if (runner.isActive(sessionId)) {
        await runner.cancelTurn(sessionId);
        return;
      }
    }
  }

  TurnStatusSnapshot turnStatus(String sessionId) {
    TurnStatusSnapshot? latestTerminal;
    for (final runner in _executions.runners) {
      final status = runner.turnStatus(sessionId);
      switch (status.state) {
        case TurnWaitState.running:
        case TurnWaitState.waiting:
        case TurnWaitState.stuck:
        case TurnWaitState.cancelling:
          return status;
        case TurnWaitState.cancelled:
        case TurnWaitState.completed:
        case TurnWaitState.failed:
          if (_isLaterTerminal(status, latestTerminal)) {
            latestTerminal = status;
          }
        case TurnWaitState.idle:
          break;
      }
    }
    final retained = _executions.recentStatus(sessionId);
    if (retained != null && _isLaterTerminal(retained, latestTerminal)) {
      latestTerminal = retained;
    }
    return latestTerminal ?? TurnStatusSnapshot.idle(sessionId);
  }

  Future<TurnCancelResult> cancelTurnById(String sessionId, String turnId, TurnCancelReason reason) async {
    for (final runner in _executions.runners) {
      if (runner.isActiveTurn(sessionId, turnId)) {
        return runner.cancelTurnById(sessionId, turnId, reason);
      }
    }
    final outcome = recentOutcome(sessionId, turnId);
    if (outcome != null) {
      if (outcome.status == TurnStatus.completed || outcome.status == TurnStatus.cancelled) {
        return TurnCancelResult(
          status: outcome.status == TurnStatus.completed ? TurnWaitState.completed : TurnWaitState.cancelled,
          releasedSessionLock: false,
        );
      }
      throw const TurnCancelException('TURN_NOT_CANCELLABLE', 'Turn is not cancellable', statusCode: 409);
    }
    throw const TurnCancelException('TURN_NOT_FOUND', 'Turn not found', statusCode: 404);
  }

  bool _isLaterTerminal(TurnStatusSnapshot candidate, TurnStatusSnapshot? current) {
    // Order terminal snapshots by their internal completion timestamp, not the
    // API `global_timeout_at` field (which is null for terminal turns).
    final candidateCompletedAt = candidate.completedAt;
    if (candidateCompletedAt == null) return current == null;
    final currentCompletedAt = current?.completedAt;
    if (currentCompletedAt == null) return true;
    return candidateCompletedAt.isAfter(currentCompletedAt);
  }

  @override
  Future<void> waitForCompletion(String sessionId, {Duration timeout = const Duration(seconds: 10)}) async {
    for (final runner in _executions.runners) {
      if (runner.isActive(sessionId)) {
        await runner.waitForCompletion(sessionId, timeout: timeout);
        return;
      }
    }
  }

  @override
  Future<TurnOutcome> waitForOutcome(String sessionId, String turnId) async {
    final retained = recentOutcome(sessionId, turnId);
    if (retained != null) return retained;
    final reservedRunner = _reservedTurnRunners[turnId];
    if (reservedRunner != null) {
      return reservedRunner.waitForOutcome(sessionId, turnId);
    }
    for (final runner in _executions.runners) {
      final cached = runner.recentOutcome(sessionId, turnId);
      if (cached != null) return cached;
      if (runner.isActiveTurn(sessionId, turnId)) {
        return runner.waitForOutcome(sessionId, turnId);
      }
    }
    throw ArgumentError('Unknown turnId: $turnId');
  }

  @override
  Future<List<String>> detectAndCleanOrphanedTurns() => _primary.detectAndCleanOrphanedTurns();

  @override
  bool consumeRecoveryNotice(String sessionId) => _primary.consumeRecoveryNotice(sessionId);

  /// Updates the per-task tool allowlist on the primary runner's guard.
  ///
  /// Used by [TaskExecutor] in single-harness mode — passes through to
  /// the primary [TurnRunner.setTaskToolFilter].
  @override
  void setTaskToolFilter(List<String>? allowedTools) {
    _primary.setTaskToolFilter(allowedTools);
  }

  /// Updates the per-task read-only mode on the primary runner's guard.
  ///
  /// Used by [TaskExecutor] in single-harness mode — passes through to
  /// the primary [TurnRunner.setTaskReadOnly].
  @override
  void setTaskReadOnly(bool readOnly) {
    _primary.setTaskReadOnly(readOnly);
  }

  Future<({ExecutionLease lease, AgentWorkspace? workspace, String agentName})> _reserveExecutionForSession(
    String sessionId, {
    ExecutionPolicy? workerPolicy,
    String? taskId,
    required bool isHumanInput,
    String? agentName,
    String? directory,
    List<String>? allowedTools,
    String? providerOverride,
    TurnProvenance? provenance,
  }) async {
    _requireAdmissionOpen();
    final session = await _sessions?.getSession(sessionId);
    final provider = providerOverride ?? session?.provider ?? _primary.providerId;
    final policy = workerPolicy ?? await _sessionExecutionPolicy(session);
    final isLogicalAgent = session?.type == SessionType.logicalAgent;
    final definitions = _agentDefinitions;
    final persistedAgent = definitions == null ? null : _persistedNamedAgent(session);
    final effectiveAgent = persistedAgent ?? agentName ?? 'main';
    if (persistedAgent != null) definitions?.call(persistedAgent)?.requireWorkspaceAvailable();
    // A channel session bound to a logical agent executes as that agent: the
    // channel surface would route it to the primary lane under the primary's
    // policy, discarding the pin, so it takes the logical-agent surface while
    // its admission stays the channel's waiting kind.
    final boundChannel = session?.type == SessionType.channel && effectiveAgent != 'main';
    final workspaceAgent = isLogicalAgent || boundChannel ? effectiveAgent : null;
    if (workspaceAgent != null && definitions != null) {
      final definition = definitions(workspaceAgent);
      if (definition == null) {
        throw StateError('Session "$sessionId" belongs to unknown agent "$workspaceAgent". Create a new conversation.');
      }
      definition.requireWorkspaceAvailable();
      AgentWorkspace.requireCurrent(
        sessionId: sessionId,
        agentId: workspaceAgent,
        pinned: session?.workspace,
        configured: definition.workspace,
      );
    }
    final surface = session?.retention == ConversationRetention.process
        ? ExecutionSurface.temporary
        : switch (session?.type) {
            SessionType.cron => ExecutionSurface.scheduler,
            SessionType.channel => boundChannel ? ExecutionSurface.logicalAgent : ExecutionSurface.channel,
            SessionType.logicalAgent => ExecutionSurface.logicalAgent,
            SessionType.task => ExecutionSurface.task,
            _ => ExecutionSurface.interactive,
          };
    final lease = await _executions.acquire(
      ExecutionRequest(
        surface: surface,
        providerId: provider,
        policy: policy,
        sessionId: sessionId,
        retention: session?.retention ?? ConversationRetention.durable,
        admission: isLogicalAgent ? ExecutionAdmission.failFast : ExecutionAdmission.wait,
        isHumanInput: isHumanInput,
        taskId: taskId,
        provenance: provenance,
        logicalAgentId: isLogicalAgent || boundChannel ? effectiveAgent : null,
        workspace: session?.workspace,
        directory: directory,
        allowedTools: allowedTools,
      ),
    );
    if (lease != null) return (lease: lease, workspace: session?.workspace, agentName: effectiveAgent);
    throw BusyTurnException(
      'Provider "$provider" worker capacity unavailable for ${policy.describe()} execution; '
      'increase providers.$provider.pool_size',
      isSameSession: false,
    );
  }

  String? _persistedNamedAgent(Session? session) {
    if (session == null || (session.type != SessionType.logicalAgent && session.type != SessionType.channel)) {
      return null;
    }
    final sessionKey = session.channelKey;
    if (sessionKey == null) {
      throw StateError('Session "${session.id}" has no persisted ownership key. Create a new conversation.');
    }
    try {
      final parsed = SessionKey.parse(sessionKey);
      if (session.type == SessionType.logicalAgent && parsed.scope != 'logical') {
        throw const FormatException('Logical-agent session key has the wrong scope');
      }
      final agentId = Uri.decodeComponent(parsed.agentId);
      if (agentId.isEmpty) throw const FormatException('Session agent id is blank');
      return agentId;
    } on FormatException catch (error) {
      throw StateError('Session "${session.id}" has invalid persisted ownership: $error. Create a new conversation.');
    } on ArgumentError catch (error) {
      throw StateError('Session "${session.id}" has invalid persisted ownership: $error. Create a new conversation.');
    }
  }

  /// Resolves the execution policy pinned to [session].
  ///
  /// Sessions without pinned routing follow the primary runner, preserving the
  /// deployment's effective placement for interactive and inherited work. A
  /// session pinned before execution mode existed has its mode derived once and
  /// persisted forward.
  Future<ExecutionPolicy> _sessionExecutionPolicy(Session? session) async {
    final resolver = _policyResolver;
    if (session == null || resolver == null) return _primary.executionPolicy;
    if (session.executionMode == null && session.securityProfile == null) return _primary.executionPolicy;
    final policy = resolver.resolveForPinnedSession(
      sessionId: session.id,
      executionMode: session.executionMode,
      securityProfile: session.securityProfile,
    );
    if (session.executionMode == null) {
      await _sessions?.updateExecutionMode(session.id, policy.mode);
    }
    return policy;
  }
}

String executeReservedTurn(
  TurnManager turns,
  String sessionId,
  String turnId,
  List<Map<String, dynamic>> messages, {
  required String? source,
  required String agentName,
}) {
  try {
    turns.executeTurn(sessionId, turnId, messages, source: source, agentName: agentName);
    return turnId;
  } catch (_) {
    turns.releaseTurn(sessionId, turnId);
    rethrow;
  }
}

ExecutionCoordinator _singleHarnessCoordinator({
  required MessageService messages,
  required AgentHarness worker,
  required BehaviorFileService behavior,
  required MemoryFileService? memoryFile,
  required SessionService? sessions,
  required KvService? kv,
  required GuardChain? guardChain,
  required TaskToolFilterGuard? taskToolFilterGuard,
  required SessionLockManager? lockManager,
  required SessionResetService? resetService,
  required ContextMonitor? contextMonitor,
  required MessageRedactor? redactor,
  required SelfImprovementService? selfImprovement,
  required UsageTracker? usageTracker,
  required EventBus? eventBus,
  required TurnLimitsConfig turnLimits,
  required Duration outcomeTtl,
  required ExecutionPolicy executionPolicy,
}) {
  final primary = TurnRunner(
    harness: worker,
    messages: messages,
    behavior: behavior,
    memoryFile: memoryFile,
    sessions: sessions,
    kv: kv,
    guardChain: guardChain,
    taskToolFilterGuard: taskToolFilterGuard,
    lockManager: lockManager,
    resetService: resetService,
    contextMonitor: contextMonitor,
    redactor: redactor,
    selfImprovement: selfImprovement,
    usageTracker: usageTracker,
    eventBus: eventBus,
    turnLimits: turnLimits,
    outcomeTtl: outcomeTtl,
    executionPolicy: executionPolicy,
  );
  return ExecutionCoordinator(
    providerCapacities: const {},
    createWorker: (_) => throw StateError('Worker execution is unavailable in single-harness mode'),
    primary: primary,
    allowPrimaryBackgroundFallback: true,
    admitExecution: (request) => primary.admitTurn(
      request.sessionId,
      isHumanInput: request.isHumanInput,
      provenance: request.provenance,
      taskId: request.taskId,
    ),
    releaseAdmission: primary.releaseAdmission,
    whenAdmissionCapacityAvailable: primary.whenAdmissionCapacityAvailable,
    outcomeTtl: outcomeTtl,
  );
}
