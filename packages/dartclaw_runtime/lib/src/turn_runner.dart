import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' as core show TurnRunner;
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner, TurnOutcome, TurnStatus, BusyTurnException;
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:uuid/uuid.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show SchemaValidator;

import 'api/sse_broadcast.dart';
import 'behavior/behavior_file_service.dart';
import 'behavior/self_improvement_service.dart';
import 'concurrency/session_lock_manager.dart';
import 'context/context_monitor.dart';
import 'conversation/admitted_exchanges.dart';
import 'conversation/turn_completion.dart';
import 'execution_coordinator.dart';
import 'governance/budget_enforcer.dart';
import 'governance/budget_exhausted_exception.dart';
import 'logging/log_context.dart';
import 'memory/daily_log_record.dart';
import 'memory/conversation_memory_audience.dart';
import 'observability/usage_tracker.dart';
import 'runtime_context_telemetry.dart';
import 'session/session_reset_service.dart';
import 'turn_governance_enforcer.dart';
import 'turn_guard_evaluator.dart';
import 'turn_manager.dart';
import 'runtime_tool_history.dart';
import 'turn_liveness_tracker.dart';
import 'turn_wait_status.dart';

part 'turn_runner_cancellation.dart';
part 'turn_runner_continuity.dart';
part 'turn_runner_recovery.dart';
part 'turn_runner_evidence.dart';
part 'turn_runner_context.dart';
part 'turn_runner_execution.dart';
part 'turn_runner_execution_loop.dart';
part 'turn_runner_memory.dart';

/// Per-harness turn execution engine.
///
/// Encapsulates the full turn lifecycle for a single [AgentHarness]: guard
/// evaluation, message persistence, event streaming, cost tracking, and crash
/// recovery. Multiple [TurnRunner] instances execute concurrently — one per
/// harness behind one coordinator lease.
class TurnRunner implements core.TurnRunner {
  static final _log = Logger('TurnRunner');
  static const _uuid = Uuid();
  static String? _harnessAgentId(String? agentName) => agentName == null || agentName == 'main' ? null : agentName;

  final AgentHarness _worker;
  final MessageService _messages;
  final BehaviorFileService _behavior;
  final MemoryFileService? _memoryFile;
  final MemoryFileService? Function(Session session, String? agentName)? _memoryFileForSession;
  final bool Function(Session session)? _dailyLogEligible;
  final String? Function(TurnProvenance?)? _currentChannelReplayScope;
  final Object? Function(String?)? _providerPolicyScope;
  final SessionService? _sessions;
  final TurnStateStore? _turnState;
  final KvService? _kv;
  final SessionLockManager _lockManager;
  final SessionResetService? _resetService;
  final ContextMonitor _contextMonitor;
  final CompactionObservationWriter? _writeCompactionObservation;
  final MessageRedactor? _redactor;
  final SelfImprovementService? _selfImprovement;
  final UsageTracker? _usageTracker;
  final SseBroadcast? _sseBroadcast;
  final TurnGuardEvaluator _guardEvaluator;
  final TurnGovernanceEnforcer _governanceEnforcer;
  final TaskToolFilterGuard? _taskToolFilterGuard;
  final LoopAction? _loopAction;
  final EventBus? _eventBus;
  final TurnLimitsConfig _turnLimits;
  final SessionLockTimerFactory _livenessTimerFactory;
  final SessionLockNow _livenessNow;
  final Duration _outcomeTtl;
  void Function(TurnOutcome outcome)? _outcomeObserver;
  RuntimeContextTelemetryObserved? _contextTelemetryObserver;
  var _isReusable = true;

  /// Tracks turn IDs that were cancelled due to mid-turn loop detection.
  final Map<String, LoopDetection> _loopDetectedTurns = {};

  /// Where this runner's harness actually executes.
  ///
  /// Defaults to host execution, so a caller wiring a container-backed harness
  /// must pass the resolved policy — it is the reported placement, the
  /// worker-reuse identity, and the predicate that keeps container-backed
  /// runners out of the reuse cache.
  @override
  final ExecutionPolicy executionPolicy;

  /// Agent provider backing this runner's harness (e.g. 'claude', 'codex').
  @override
  final String providerId;

  final _progressController = StreamController<TurnProgressEvent>.broadcast();
  Duration _statusTickInterval = Duration.zero;
  final Map<String, TurnProgressSnapshot Function()> _turnProgressSnapshots = {};
  final _turnToolHooks = Map<String, TurnToolHookCallbackHandler>.of(const {});

  final Map<String, TurnContext> _activeTurns = {};
  final Map<String, _LiveProviderContext> _liveContexts = {};
  final _recoveryStops = <String, Completer<_RecoveryOutcome>>{};
  final HistoryConfig _historyConfig;
  final ExecutionCoordinator Function()? _recoveryExecutions;
  final Set<String> _cancelledTurns = {};
  final Set<String> _cancellingTurns = {};
  final Set<String> _externallyAdmittedTurns = {};
  final Set<String> _externallyCompletedTurns = {};
  final _postProviderTurns = <String>{};
  final Set<String> _acceptedCancelCleanupPending = {};
  final Map<String, Future<void>> _acceptedCancelRecovery = {};
  final Map<String, ({TurnOutcome outcome, DateTime expiresAt})> _recentOutcomes = {};
  final Map<String, String> _recentTaskIds = {};
  final Map<String, Completer<TurnOutcome>> _outcomePending = {};
  final Map<String, ({String sessionId, Completer<void> completer})> _executionSettledPending = {};
  final Map<String, String> _turnPolicyOwners = {};
  final Set<String> _recoveredSessions = {};
  final Map<String, TurnLivenessTracker> _runtimeWaits = {};
  final Map<String, ({TurnLimitBreach breach, Duration budget})> _limitBreaches = {};
  RuntimeToolApprovalRequested? _toolApprovalRequested;
  RuntimeToolApprovalClosed? _toolApprovalClosed;
  RuntimeToolHistoryObserved? _toolHistoryObserved;
  Future<void> _toolHistoryWrites = Future<void>.value();
  final Map<String, BehaviorPromptProvenance> _promptProvenance = {};
  final Map<String, ClaudeUsageSnapshot> _processUsageBaselines = {};
  final Set<String> _processUsageSeen = {};

  /// Installs the coordinator-owned observer for terminal turn outcomes.
  @internal
  void setOutcomeObserver(void Function(TurnOutcome outcome)? observer) {
    _outcomeObserver = observer;
  }

  void setToolApprovalObservers({
    required RuntimeToolApprovalRequested? requested,
    required RuntimeToolApprovalClosed? closed,
  }) {
    _toolApprovalRequested = requested;
    _toolApprovalClosed = closed;
  }

  void setToolHistoryObserver(RuntimeToolHistoryObserved? observer) {
    _toolHistoryObserved = observer;
  }

  Future<void> resolveToolApproval({required String turnId, required String requestId, required bool approved}) async {
    final active = _activeTurns.values.where((context) => context.turnId == turnId).firstOrNull;
    if (active == null) throw StateError('Approval turn is no longer active');
    final worker = _worker;
    if (worker is! HarnessToolApprovalResponder) {
      throw StateError('Active provider does not expose runtime approval responses');
    }
    await (worker as HarnessToolApprovalResponder).resolveToolApproval(
      turnId: turnId,
      requestId: requestId,
      approved: approved,
    );
  }

  bool canResolveToolApproval({required String turnId, required String requestId}) {
    if (!_activeTurns.values.any((context) => context.turnId == turnId)) return false;
    final worker = _worker;
    return worker is HarnessToolApprovalResponder &&
        (worker as HarnessToolApprovalResponder).canResolveToolApproval(turnId: turnId, requestId: requestId);
  }

  @internal
  void setContextTelemetryObserver(RuntimeContextTelemetryObserved? observer) {
    _contextTelemetryObserver = observer;
  }

  new({
    required AgentHarness harness,
    required MessageService messages,
    required BehaviorFileService behavior,
    MemoryFileService? memoryFile,
    MemoryFileService? Function(Session session, String? agentName)? memoryFileForSession,
    bool Function(Session session)? dailyLogEligible,
    String? Function(TurnProvenance?)? currentChannelReplayScope,
    Object? Function(String?)? providerPolicyScope,
    SessionService? sessions,
    TurnStateStore? turnState,
    KvService? kv,
    GuardChain? guardChain,
    TaskToolFilterGuard? taskToolFilterGuard,
    SessionLockManager? lockManager,
    SessionResetService? resetService,
    ContextMonitor? contextMonitor,
    CompactionObservationWriter? writeCompactionObservation,
    MessageRedactor? redactor,
    SelfImprovementService? selfImprovement,
    UsageTracker? usageTracker,
    HistoryConfig historyConfig = const HistoryConfig(),
    ExecutionCoordinator Function()? recoveryExecutions,
    SseBroadcast? sseBroadcast,
    TurnGuardEvaluator? guardEvaluator,
    TurnGovernanceEnforcer? governanceEnforcer,
    SlidingWindowRateLimiter? globalRateLimiter,
    BudgetEnforcer? budgetEnforcer,
    LoopDetector? loopDetector,
    LoopAction? loopAction,
    EventBus? eventBus,
    required TurnLimitsConfig turnLimits,
    SessionLockTimerFactory? turnMonitorTimerFactory,
    SessionLockNow? turnMonitorNow,
    Duration outcomeTtl = const Duration(seconds: 30),
    BudgetWarningNotifier? budgetWarningNotifier,
    this.executionPolicy = const ExecutionPolicy.host(),
    this.providerId = 'claude',
  }) : _worker = harness,
       _messages = messages,
       _behavior = behavior,
       _memoryFile = memoryFile,
       _memoryFileForSession = memoryFileForSession,
       _dailyLogEligible = dailyLogEligible,
       _currentChannelReplayScope = currentChannelReplayScope,
       _providerPolicyScope = providerPolicyScope,
       _sessions = sessions,
       _turnState = turnState,
       _kv = kv,
       _lockManager = lockManager ?? SessionLockManager(timerFactory: turnMonitorTimerFactory, now: turnMonitorNow),
       _resetService = resetService,
       _contextMonitor = contextMonitor ?? ContextMonitor(),
       _writeCompactionObservation = writeCompactionObservation,
       _redactor = redactor,
       _selfImprovement = selfImprovement,
       _usageTracker = usageTracker,
       _historyConfig = historyConfig,
       _recoveryExecutions = recoveryExecutions,
       _sseBroadcast = sseBroadcast,
       _guardEvaluator =
           guardEvaluator ??
           TurnGuardEvaluator(
             guardChain: guardChain,
             messages: messages,
             sessions: sessions,
             selfImprovement: selfImprovement,
           ),
       _governanceEnforcer =
           governanceEnforcer ??
           TurnGovernanceEnforcer(
             budgetEnforcer: budgetEnforcer,
             globalRateLimiter: globalRateLimiter,
             loopDetector: loopDetector,
             loopAction: loopAction,
             sseBroadcast: sseBroadcast,
             eventBus: eventBus,
             budgetWarningNotifier: budgetWarningNotifier,
           ),
       _taskToolFilterGuard = taskToolFilterGuard,
       _loopAction = loopAction,
       _eventBus = eventBus,
       _turnLimits = turnLimits,
       _livenessTimerFactory = turnMonitorTimerFactory ?? Timer.new,
       _livenessNow = turnMonitorNow ?? DateTime.now,
       _outcomeTtl = outcomeTtl;

  // ---------------------------------------------------------------------------
  // Public API
  // ---------------------------------------------------------------------------

  /// The underlying harness managed by this runner.
  @override
  AgentHarness get harness => _worker;

  bool hasLiveContext(String sessionId, String? contextId) =>
      contextId != null &&
      _liveContexts[sessionId]?.observation.id == contextId &&
      _worker is ContextReadingSource &&
      (_worker as ContextReadingSource).retainsContext(sessionId);

  /// Current grant for chat-origin history, including delegated workflow history.
  String? channelReplayGrantFor(TurnProvenance? provenance) => _currentChannelReplayScope?.call(provenance);

  /// Turn budgets enforced by this runner.
  @internal
  TurnLimitsConfig get turnLimits => _turnLimits;

  @internal
  bool get isReusable => _isReusable;

  /// Structured progress events for the current turn.
  ///
  /// Replaces direct harness event subscription for progress tracking.
  /// Subscribers receive [TurnProgressEvent] subtypes that include a
  /// [TurnProgressSnapshot] at the time of emission.
  Stream<TurnProgressEvent> get progressEvents => _progressController.stream;

  /// Sets the periodic status tick interval. When positive, a
  /// [StatusTickProgressEvent] is emitted at this interval during turns.
  /// Defaults to [Duration.zero] (no ticks).
  set statusTickInterval(Duration interval) => _statusTickInterval = interval;

  @override
  Iterable<String> get activeSessionIds => _activeTurns.keys;

  @override
  bool isActive(String sessionId) => _activeTurns.containsKey(sessionId);

  @override
  String? activeTurnId(String sessionId) => _activeTurns[sessionId]?.turnId;

  @override
  bool isActiveTurn(String sessionId, String turnId) => _activeTurns[sessionId]?.turnId == turnId;

  @override
  TurnOutcome? recentOutcome(String sessionId, String turnId) {
    _evictExpiredOutcomes();
    final entry = _recentOutcomes[turnId];
    if (entry == null) return null;
    return entry.outcome.sessionId == sessionId ? entry.outcome : null;
  }

  /// Reserves a new turn slot for [sessionId].
  /// Returns the new [turnId]. Throws [BusyTurnException] if global cap reached.
  /// Same-session requests queue behind the active turn.
  /// Call [executeTurn] to start async execution, or [releaseTurn] to roll back.
  ///
  /// [outputSchemaWhenSupported] declares that the caller validates the result
  /// host-side: a harness without typed readback gets [outputSchema] only where
  /// its provider can constrain the reply to it, and none otherwise. Left false,
  /// the caller needs the typed payload, so a harness without readback is
  /// refused by name.
  @override
  Future<String> reserveTurn(
    String sessionId, {
    String agentName = 'main',
    String? directory,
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
    BehaviorFileService? behaviorOverride,
    List<String>? allowedTools,
    bool readOnly = false,
    PromptScope? promptScope,
    TurnOrigin? origin,
    TurnProvenance? provenance,
  }) async {
    await admitTurn(sessionId, isHumanInput: isHumanInput, provenance: provenance, taskId: taskId);
    try {
      return await _reserveTurnState(
        sessionId,
        agentName: agentName,
        directory: directory,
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
        behaviorOverride: behaviorOverride,
        isHumanInput: isHumanInput,
        allowedTools: allowedTools,
        readOnly: readOnly,
        promptScope: promptScope,
        origin: origin,
        provenance: provenance,
        externallyAdmitted: false,
      );
    } catch (_) {
      releaseAdmission(sessionId);
      rethrow;
    }
  }

  /// Applies deployment governance and session admission before execution allocation.
  ///
  /// The session lock is taken before the loop-chain and rate-limit checks:
  /// both record state, so an attempt the global cap rejects must not have
  /// counted. Only the read-only budget check precedes the lock.
  Future<void> admitTurn(
    String sessionId, {
    required bool isHumanInput,
    TurnProvenance? provenance,
    String? taskId,
  }) async {
    await _governanceEnforcer.checkBudget(sessionId, provenance: provenance, taskId: taskId);

    await _lockManager.acquire(
      sessionId,
      waitWarningAfter: const Duration(seconds: 30),
      stuckAfter: const Duration(seconds: 120),
      onWaiting: () => _emitWaitState(sessionId, TurnWaitState.waiting),
      onStuck: () => _emitWaitState(sessionId, TurnWaitState.stuck),
    );
    try {
      await _governanceEnforcer.checkLoopPreTurn(
        sessionId,
        isHumanInput: isHumanInput,
        provenance: provenance,
        taskId: taskId,
      );
      await _governanceEnforcer.awaitRateLimitWindow();
    } catch (_) {
      _lockManager.release(sessionId);
      rethrow;
    }
  }

  /// Reserves turn-local state after the coordinator has admitted the session.
  ///
  /// [outputSchemaWhenSupported] carries the same contract as on [reserveTurn]:
  /// the caller validates the result host-side, so a harness without typed
  /// readback gets the schema only where its provider can constrain the reply.
  Future<String> reserveAdmittedTurn(
    String sessionId, {
    String agentName = 'main',
    String? directory,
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
    BehaviorFileService? behaviorOverride,
    List<String>? allowedTools,
    bool readOnly = false,
    PromptScope? promptScope,
    TurnOrigin? origin,
    TurnProvenance? provenance,
  }) async => _reserveTurnState(
    sessionId,
    agentName: agentName,
    directory: directory,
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
    behaviorOverride: behaviorOverride,
    isHumanInput: isHumanInput,
    allowedTools: allowedTools,
    readOnly: readOnly,
    promptScope: promptScope,
    origin: origin,
    provenance: provenance,
    externallyAdmitted: true,
  );

  /// The single gate on provider-applied schemas — no caller may keep its own.
  ///
  /// The refusal has to happen here rather than at the harness: a caller that
  /// leaves [whenSupported] false needs the typed payload, and a harness that
  /// only constrains the reply would accept the schema and answer with text.
  Map<String, dynamic>? _harnessOutputSchema(Map<String, dynamic>? outputSchema, bool whenSupported) {
    if (outputSchema == null || _worker.supportsStructuredOutput) return outputSchema;
    if (!whenSupported) {
      throw UnsupportedHarnessCapabilityException(
        provider: _worker.runtimeType.toString(),
        capability: AgentHarness.structuredOutputCapability,
      );
    }
    return _worker.supportsOutputSchemaConstraint ? outputSchema : null;
  }

  Future<String> _reserveTurnState(
    String sessionId, {
    required String agentName,
    required String? directory,
    required String? model,
    required String? effort,
    required String? systemPromptOverride,
    required int? maxTurns,
    required Map<String, dynamic>? outputSchema,
    required bool outputSchemaWhenSupported,
    required String? providerSessionId,
    required bool requestProviderSessionResume,
    required String? taskId,
    required Duration? turnTimeout,
    required BehaviorFileService? behaviorOverride,
    required bool isHumanInput,
    required List<String>? allowedTools,
    required bool readOnly,
    required PromptScope? promptScope,
    required TurnOrigin? origin,
    required TurnProvenance? provenance,
    required bool externallyAdmitted,
  }) async {
    // One turn per worker at a time. A provider process — Claude Code's
    // stream-json session, Codex's app-server — drives one turn, and a
    // `DeltaEvent` carries no turn identity, so a second concurrent turn on
    // this runner corrupts both: two providers' output assembled into one
    // buffer, and two overlapping turns driven into one process. Session
    // admission cannot see this: it locks per session, and parallel workflow
    // steps are distinct sessions sharing one leased worker.
    //
    // This is the invariant's backstop, not its scheduler — capacity and
    // idle-worker selection belong to `ExecutionCoordinator`. Reaching here
    // means something admitted two turns onto one worker.
    final busy = _activeTurns.entries.firstOrNull;
    if (busy != null) {
      throw BusyTurnException(
        'This worker is already running a turn for session ${busy.key}',
        isSameSession: busy.key == sessionId,
      );
    }

    final turnId = _uuid.v4();
    final startedAt = DateTime.now();
    _activeTurns[sessionId] = TurnContext(
      turnId: turnId,
      sessionId: sessionId,
      agentName: agentName,
      startedAt: startedAt,
      directory: directory,
      model: model,
      effort: effort,
      systemPromptOverride: systemPromptOverride,
      maxTurns: maxTurns,
      outputSchema: _harnessOutputSchema(outputSchema, outputSchemaWhenSupported),
      providerSessionId: providerSessionId,
      requestProviderSessionResume: requestProviderSessionResume,
      taskId: taskId,
      turnTimeout: turnTimeout,
      behaviorOverride: behaviorOverride,
      isHumanInput: isHumanInput,
      allowedTools: allowedTools,
      readOnly: readOnly,
      promptScope: promptScope,
      origin: origin,
      provenance: provenance,
    );
    if (_turnState case final store?) {
      try {
        if (!store.requiresReservation || await _sessions?.retentionFor(sessionId) != ConversationRetention.process) {
          await store.set(sessionId, turnId, startedAt);
        }
      } on Object catch (e, st) {
        if (store.requiresReservation) {
          _activeTurns.remove(sessionId);
          rethrow;
        }
        _log.warning('Failed to persist turn state for crash recovery', e, st);
      }
    }
    if (externallyAdmitted) _externallyAdmittedTurns.add(turnId);
    // A reservation released without execution has no waiter to receive its error.
    _outcomePending[turnId] = Completer<TurnOutcome>()..future.ignore();
    final settled = Completer<void>();
    settled.future.ignore();
    _executionSettledPending[turnId] = (sessionId: sessionId, completer: settled);
    _resetService?.touchActivity(sessionId);
    _emitWaitState(sessionId, TurnWaitState.running);

    return turnId;
  }

  void _forgetReservation(TurnContext active, {String? during}) {
    unawaited(
      _turnState?.delete(active.sessionId, turnId: active.turnId, startedAt: active.startedAt).catchError((
        Object error,
        StackTrace stack,
      ) {
        _log.warning('Failed to clean up turn state${during == null ? '' : ' during $during'}', error, stack);
      }),
    );
  }

  void releaseAdmission(String sessionId) => _lockManager.release(sessionId);

  Future<void> whenAdmissionCapacityAvailable() => _lockManager.whenCapacityAvailable();

  /// Launches async execution for a previously [reserveTurn]'d turn.
  @override
  void executeTurn(
    String sessionId,
    String turnId,
    List<Map<String, dynamic>> messages, {
    String? source,
    String agentName = 'main',
    LogicalAgentResponseCheck? checkResponse,
  }) {
    unawaited(
      _runTurnAndSettle(
        sessionId: sessionId,
        turnId: turnId,
        messages: messages,
        source: source,
        checkResponse: checkResponse,
      ),
    );
  }

  /// Rolls back a [reserveTurn] reservation without executing.
  @override
  void releaseTurn(String sessionId, String turnId) {
    final active = _activeTurns[sessionId];
    if (active == null || active.turnId != turnId) return;
    _forgetReservation(active, during: 'release');
    _activeTurns.remove(sessionId);
    if (!_externallyAdmittedTurns.contains(turnId)) _lockManager.release(sessionId);
    _outcomePending.remove(turnId)?.completeError(StateError('Turn released without execution'));
    _completeExecutionSettlement(turnId);
  }

  @override
  Future<void> resetSessionContinuity(String sessionId) async {
    if (_activeTurns.containsKey(sessionId)) {
      throw BusyTurnException('Cannot reset session continuity while a turn is in progress', isSameSession: true);
    }
    _recentOutcomes.removeWhere((_, entry) => entry.outcome.sessionId == sessionId);
    _recoveredSessions.remove(sessionId);
    _turnProgressSnapshots.remove(sessionId);
    _forceClearTurnPolicy(sessionId);
    await _turnState?.delete(sessionId);
    if (_liveContexts.remove(sessionId) != null) {
      unawaited(_publishContextReading(sessionId, null, null));
    }
    await _worker.resetSessionContinuity(sessionId);
  }

  Future<String> startTurn(
    String sessionId,
    List<Map<String, dynamic>> messages, {
    String? source,
    String agentName = 'main',
    String? model,
    String? effort,
    String? systemPromptOverride,
    int? maxTurns,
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
      taskId: taskId,
      turnTimeout: turnTimeout,
      isHumanInput: isHumanInput,
      allowedTools: allowedTools,
      readOnly: readOnly,
      promptScope: promptScope,
      origin: origin,
      provenance: provenance,
    );
    executeTurn(sessionId, turnId, messages, source: source, agentName: agentName);
    return turnId;
  }

  @override
  Future<void> cancelTurn(String sessionId) async {
    final turnId = _activeTurns[sessionId]?.turnId;
    if (turnId == null) return;
    try {
      await cancelTurnById(sessionId, turnId, TurnCancelReason.operatorCancel, enforceCanCancel: false);
    } on TurnCancelException catch (e) {
      if (e.code != 'TURN_NOT_CANCELLABLE') rethrow;
      final settlement = waitForExecutionSettled(sessionId, turnId);
      await settlement;
    }
  }

  /// Stops the exact execution, surfacing a failed cancellation even if its turn is still running.
  Future<void> stopTaskTurn(String sessionId, String turnId) async {
    if (isActiveTurn(sessionId, turnId)) {
      try {
        await cancelTurnById(
          sessionId,
          turnId,
          TurnCancelReason.operatorCancel,
          enforceCanCancel: false,
          restartWorker: false,
        );
      } on TurnCancelException catch (error) {
        if (error.code != 'TURN_NOT_CANCELLABLE') rethrow;
      }
    }
    await _awaitAcceptedCancelRecovery(sessionId);
    await waitForExecutionSettled(sessionId, turnId);
  }

  @override
  Future<void> waitForCompletion(String sessionId, {Duration timeout = const Duration(seconds: 10)}) async {
    final turnId = _activeTurns[sessionId]?.turnId;
    if (turnId == null) return;

    final pending = _outcomePending[turnId];
    if (pending == null) return;

    await pending.future.timeout(timeout);
  }

  @override
  Future<TurnOutcome> waitForOutcome(String sessionId, String turnId) async {
    final cached = recentOutcome(sessionId, turnId);
    if (cached != null) return cached;

    final pending = _outcomePending[turnId];
    if (pending != null) return pending.future;

    throw ArgumentError('Unknown turnId: $turnId');
  }

  /// Waits until provider execution and any accepted-cancel recovery have both settled.
  Future<void> waitForExecutionSettled(String sessionId, String turnId) async {
    final pending = _executionSettledPending[turnId];
    if (pending != null) {
      if (pending.sessionId != sessionId) throw ArgumentError('Unknown turnId: $turnId');
      return pending.completer.future;
    }
    if (recentOutcome(sessionId, turnId) != null) return;
    throw ArgumentError('Unknown turnId: $turnId');
  }

  void _installTurnPolicy(
    String sessionId,
    String turnId,
    List<String>? allowedTools,
    bool readOnly, {
    required bool allowClaudeStructuredOutput,
  }) {
    _turnPolicyOwners[sessionId] = turnId;
    _taskToolFilterGuard?.setSessionToolFilter(
      sessionId,
      allowedTools,
      allowClaudeStructuredOutput: allowClaudeStructuredOutput,
    );
    _taskToolFilterGuard?.setSessionReadOnly(sessionId, readOnly);
  }

  void _clearTurnPolicy(String sessionId, String turnId) {
    if (_turnPolicyOwners[sessionId] != turnId) return;
    _forceClearTurnPolicy(sessionId);
  }

  void _forceClearTurnPolicy(String sessionId) {
    _turnPolicyOwners.remove(sessionId);
    _taskToolFilterGuard?.setSessionToolFilter(sessionId, null);
    _taskToolFilterGuard?.setSessionReadOnly(sessionId, false);
  }

  /// Configures a best-effort notifier for newly emitted budget warnings.
  set budgetWarningNotifier(BudgetWarningNotifier? notifier) {
    _governanceEnforcer.budgetWarningNotifier = notifier;
  }

  /// Configures a best-effort notifier for loop detection events.
  set loopDetectionNotifier(LoopDetectionNotifier? notifier) {
    _governanceEnforcer.loopDetectionNotifier = notifier;
  }

  /// Updates the per-task tool allowlist on the underlying [TaskToolFilterGuard].
  ///
  /// Called by [TaskExecutor] before each task turn to activate filtering,
  /// and after the turn (with null) to restore pass-through mode.
  /// No-op when this runner has no [TaskToolFilterGuard].
  @override
  void setTaskToolFilter(List<String>? allowedTools) {
    _taskToolFilterGuard?.allowedTools = allowedTools;
  }

  /// Enables or disables per-task read-only enforcement.
  ///
  /// When enabled, the underlying [TaskToolFilterGuard] blocks mutating shell
  /// commands and file-edit tools for the duration of the task turn.
  @override
  void setTaskReadOnly(bool readOnly) {
    _taskToolFilterGuard?.readOnly = readOnly;
  }

  // ---------------------------------------------------------------------------
  // Internal
  // ---------------------------------------------------------------------------
}
