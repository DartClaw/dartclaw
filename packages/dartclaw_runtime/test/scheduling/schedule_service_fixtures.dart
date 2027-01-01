import 'dart:async';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';

/// Shared fixtures for the `ScheduleService` suites.
///
/// `schedule_service_test.dart` and `schedule_service_once_test.dart` drive the
/// same service through the same fakes; keeping one copy is what stops the two
/// suites from drifting into two different notions of a fired job.
ScheduledJob cronJob(String id, String expression) =>
    ScheduledJob.fromConfig({'id': id, 'prompt': 'Run $id', 'schedule': expression, 'delivery': 'none'});

/// A runtime-registered job: never config-declared, so a live application must
/// leave it exactly where it is.
ScheduledJob builtInJob(String id) =>
    ScheduledJob(id: id, scheduleType: ScheduleType.interval, intervalMinutes: 30, onExecute: () async => 'done');

/// Configurable fake for execution tests.
class ConfigurableTurnManager implements TurnManager {
  int startTurnCallCount = 0;
  List<Map<String, dynamic>>? lastMessages;
  bool shouldFail = false;
  bool returnFailedOutcome = false;
  bool failedBeforeDispatch = false;

  /// Ends the turn as cancelled, with [cancellationCause] as its error message.
  bool returnCancelledOutcome = false;
  String? cancellationCause;
  String responseText = 'simulated assistant output';

  /// Captured model/effort from the most recent reservation.
  String? lastModel;
  String? lastEffort;
  List<String>? lastAllowedTools;
  TurnProvenance? lastProvenance;
  String? lastPrompt;

  /// Runs inside [reserveTurn], where the real manager waits for a worker or refuses the turn.
  Future<void> Function(String sessionId)? onReserveTurn;

  /// Runs once the turn is handed to the provider; the outcome waits for it.
  Future<void> Function(String sessionId)? onStartTurn;

  final reservedTurnIds = <String>[];
  final releasedTurnIds = <String>[];
  final Map<String, Future<TurnOutcome>> _pending = {};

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
  }) async {
    lastModel = model;
    lastEffort = effort;
    lastAllowedTools = allowedTools;
    lastProvenance = provenance;
    final turnId = 'fake-turn-${reservedTurnIds.length + 1}';
    reservedTurnIds.add(turnId);
    await onReserveTurn?.call(sessionId);
    return turnId;
  }

  @override
  void releaseTurn(String sessionId, String turnId) => releasedTurnIds.add(turnId);

  @override
  void executeTurn(
    String sessionId,
    String turnId,
    List<Map<String, dynamic>> messages, {
    String? source,
    String agentName = 'main',
    LogicalAgentResponseCheck? checkResponse,
  }) {
    startTurnCallCount++;
    lastMessages = messages;
    lastPrompt = messages.single['content'] as String?;
    _pending[turnId] = _run(sessionId, turnId)..ignore();
  }

  Future<TurnOutcome> _run(String sessionId, String turnId) async {
    if (shouldFail) throw Exception('Simulated provider failure');
    await onStartTurn?.call(sessionId);
    final status = returnCancelledOutcome
        ? TurnStatus.cancelled
        : returnFailedOutcome
        ? TurnStatus.failed
        : TurnStatus.completed;
    return TurnOutcome(
      turnId: turnId,
      sessionId: sessionId,
      status: status,
      errorMessage: returnFailedOutcome ? 'simulated failure' : cancellationCause,
      responseText: status == TurnStatus.completed ? responseText : null,
      failedBeforeDispatch: returnFailedOutcome && failedBeforeDispatch,
      completedAt: DateTime.now(),
    );
  }

  @override
  Future<TurnOutcome> waitForOutcome(String sessionId, String turnId) =>
      _pending[turnId] ?? (throw ArgumentError('Unknown turnId: $turnId'));

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class FakeSessionService implements SessionService {
  final Map<String, Session> keyedSessions = {};

  @override
  Future<Session> getOrCreateByKey(
    String key, {
    SessionType type = SessionType.user,
    String? provider,
    String? securityProfile,
    ExecutionMode? executionMode,
    AgentWorkspace? workspace,
  }) async {
    return keyedSessions.putIfAbsent(
      key,
      () => Session(
        id: 'fake-uuid-for-$key',
        type: type,
        provider: provider,
        securityProfile: securityProfile,
        executionMode: executionMode,
        workspace: workspace,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      ),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class ManualTimer implements Timer {
  final Duration duration;
  final void Function() _callback;
  var _isActive = true;

  new(this.duration, this._callback);

  void fire() {
    if (!_isActive) return;
    _isActive = false;
    _callback();
  }

  @override
  bool get isActive => _isActive;

  @override
  int get tick => _isActive ? 0 : 1;

  @override
  void cancel() {
    _isActive = false;
  }
}
