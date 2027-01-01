import 'dart:async';

import 'package:dartclaw_core/dartclaw_core.dart';

/// Controllable [AgentHarness] test double for turn-driven tests.
class FakeAgentHarness extends AgentHarness implements HarnessProcessContainment {
  @override
  bool get ownsAllExecutionProcesses => true;

  final StreamController<BridgeEvent> _eventsController;
  final PromptStrategy _promptStrategy;
  final bool _autoTransitionState;
  final bool _supportsCostReporting;
  final bool _supportsToolApproval;
  final bool _supportsStreaming;
  final bool _supportsCachedTokens;
  final bool _supportsStructuredOutput;
  final bool _supportsOutputSchemaConstraint;
  final bool _supportsNoWorkTools;
  final bool _supportsMaxTurns;
  final bool _supportsProviderSessionResume;
  final bool _supportsSessionContinuity;
  WorkerState _state;
  Completer<TurnResult>? _turnCompleter;
  Completer<void> _turnInvokedCompleter = Completer<void>();

  @override
  bool get isRootProcessTerminationConfirmed => true;

  /// Creates a fake harness with optional lifecycle and prompt configuration.
  new({
    PromptStrategy promptStrategy = PromptStrategy.replace,
    WorkerState initialState = WorkerState.idle,
    bool autoTransitionState = true,
    bool supportsCostReporting = true,
    bool supportsToolApproval = true,
    bool supportsStreaming = true,
    bool supportsCachedTokens = false,
    bool supportsStructuredOutput = false,
    bool supportsOutputSchemaConstraint = false,
    bool supportsNoWorkTools = false,
    bool supportsMaxTurns = false,
    bool supportsProviderSessionResume = false,
    bool supportsSessionContinuity = false,
    StreamController<BridgeEvent>? eventsController,
  }) : _promptStrategy = promptStrategy,
       _state = initialState,
       _autoTransitionState = autoTransitionState,
       _supportsCostReporting = supportsCostReporting,
       _supportsToolApproval = supportsToolApproval,
       _supportsStreaming = supportsStreaming,
       _supportsCachedTokens = supportsCachedTokens,
       _supportsStructuredOutput = supportsStructuredOutput,
       _supportsOutputSchemaConstraint = supportsOutputSchemaConstraint,
       _supportsNoWorkTools = supportsNoWorkTools,
       _supportsMaxTurns = supportsMaxTurns,
       _supportsProviderSessionResume = supportsProviderSessionResume,
       _supportsSessionContinuity = supportsSessionContinuity,
       _eventsController = eventsController ?? StreamController<BridgeEvent>.broadcast();

  /// Whether [start] has been called.
  bool startCalled = false;

  /// Whether [cancel] has been called.
  bool cancelCalled = false;

  /// Whether [stop] has been called.
  bool stopCalled = false;

  /// Whether [dispose] has been called.
  bool disposeCalled = false;

  /// Number of [turn] invocations observed.
  int turnCallCount = 0;

  /// Session ids passed to [resetSessionContinuity], in call order.
  final resetContinuitySessions = <String>[];

  /// Most recent turn session id.
  String? lastSessionId;

  /// Most recent logical-agent ID.
  String? lastAgentId;

  /// Most recent turn message payload.
  List<Map<String, dynamic>>? lastMessages;

  /// Most recent system prompt.
  String? lastSystemPrompt;

  /// Most recent MCP server config.
  Map<String, dynamic>? lastMcpServers;

  /// Most recent provider-native session identity.
  String? lastProviderSessionId;

  /// Whether the last turn requested a durably resumable provider session.
  bool lastRequestProviderSessionResume = false;

  /// Most recent directory override.
  String? lastDirectory;

  /// Most recent model override.
  String? lastModel;

  /// Most recent effort override.
  String? lastEffort;

  /// Most recent max-turns override.
  int? lastMaxTurns;

  /// Most recent output schema, recorded exactly as the caller passed it.
  Map<String, dynamic>? lastOutputSchema;

  /// Payload [completeSuccess] returns on [TurnResult.structuredOutput] when the
  /// caller supplies no explicit result.
  Map<String, dynamic>? structuredOutputResponse;

  @override
  PromptStrategy get promptStrategy => _promptStrategy;

  @override
  bool get supportsCostReporting => _supportsCostReporting;

  @override
  bool get supportsToolApproval => _supportsToolApproval;

  @override
  bool get supportsStreaming => _supportsStreaming;

  @override
  bool get supportsCachedTokens => _supportsCachedTokens;

  @override
  bool get supportsStructuredOutput => _supportsStructuredOutput;

  @override
  bool get supportsOutputSchemaConstraint => _supportsOutputSchemaConstraint;

  @override
  bool get supportsNoWorkTools => _supportsNoWorkTools;

  @override
  bool get supportsMaxTurns => _supportsMaxTurns;

  @override
  bool get supportsProviderSessionResume => _supportsProviderSessionResume;

  @override
  bool get supportsSessionContinuity => _supportsSessionContinuity;

  @override
  WorkerState get state => _state;

  @override
  Stream<BridgeEvent> get events => _eventsController.stream;

  /// Whether a turn is currently pending completion.
  bool get hasPendingTurn {
    final completer = _turnCompleter;
    return completer != null && !completer.isCompleted;
  }

  /// Resolves when the next [turn] call is observed.
  Future<void> get turnInvoked => _turnInvokedCompleter.future;

  /// Alias for [turnInvoked] kept for compatibility with existing tests.
  Future<void> get turnStarted => turnInvoked;

  /// Forces the fake harness into [state].
  void setState(WorkerState state) {
    _state = state;
  }

  @override
  Future<void> start() async {
    startCalled = true;
    if (_autoTransitionState && _state == WorkerState.stopped) {
      _state = WorkerState.idle;
    }
  }

  @override
  Future<TurnResult> turn({
    required String sessionId,
    required List<Map<String, dynamic>> messages,
    required String systemPrompt,
    String? agentId,
    Map<String, dynamic>? mcpServers,
    String? providerSessionId,
    bool requestProviderSessionResume = false,
    String? directory,
    String? model,
    String? effort,
    int? maxTurns,
    Map<String, dynamic>? outputSchema,
  }) async {
    AgentHarness.requireProviderSessionResumeSupport(this, providerSessionId, requestProviderSessionResume);
    AgentHarness.requireStructuredOutputSupport(this, outputSchema);
    // One turn per harness at a time, asserted rather than assumed. A real
    // provider process drives one turn — and a `DeltaEvent` carries no turn
    // identity, so a second concurrent turn interleaves both outputs into both
    // buffers. Every suite that drives this fake is a guard for that invariant
    // because of this line.
    //
    // Cancelled turns are exempt: the runner deliberately starts the next turn
    // after cancel recovery, and a harness whose `cancel()` never settles the
    // completer (`HangingCancelHarness`) would otherwise read as in-flight
    // forever. `cancelCalled` is the one signal every override sets.
    final inFlight = _turnCompleter;
    if (inFlight != null && !inFlight.isCompleted && !cancelCalled) {
      throw StateError(
        'FakeAgentHarness.turn() re-entered while a turn is in flight '
        '(session $sessionId; in-flight session $lastSessionId)',
      );
    }
    turnCallCount += 1;
    lastSessionId = sessionId;
    lastAgentId = agentId;
    lastMessages = List<Map<String, dynamic>>.unmodifiable(
      messages.map((message) => Map<String, dynamic>.from(message)),
    );
    lastSystemPrompt = systemPrompt;
    lastMcpServers = mcpServers == null
        ? null
        : Map<String, dynamic>.unmodifiable(Map<String, dynamic>.from(mcpServers));
    lastProviderSessionId = providerSessionId;
    lastRequestProviderSessionResume = requestProviderSessionResume;
    lastDirectory = directory;
    lastModel = model;
    lastEffort = effort;
    lastMaxTurns = maxTurns;
    lastOutputSchema = outputSchema;

    if (_autoTransitionState) {
      _state = WorkerState.busy;
    }

    _turnCompleter = Completer<TurnResult>();
    if (!_turnInvokedCompleter.isCompleted) {
      _turnInvokedCompleter.complete();
    }
    return _turnCompleter!.future;
  }

  @override
  Future<void> resetSessionContinuity(String sessionId) async {
    resetContinuitySessions.add(sessionId);
  }

  @override
  Future<void> cancel() async {
    cancelCalled = true;
    completeError(StateError('Cancelled'));
  }

  @override
  Future<void> stop() async {
    stopCalled = true;
    if (_autoTransitionState) {
      _state = WorkerState.stopped;
    }
  }

  @override
  Future<void> dispose() async {
    disposeCalled = true;
    if (_autoTransitionState) {
      _state = WorkerState.stopped;
    }
    if (!_eventsController.isClosed) {
      await _eventsController.close();
    }
  }

  /// Emits a bridge [event] on the broadcast events stream.
  void emit(BridgeEvent event) {
    if (!_eventsController.isClosed) {
      _eventsController.add(event);
    }
  }

  /// Completes the current turn successfully, defaulting to a bare success
  /// carrying [structuredOutputResponse].
  void completeSuccess([TurnResult? result]) {
    final completer = _turnCompleter;
    if (completer == null || completer.isCompleted) {
      return;
    }
    completer.complete(result ?? TurnResult(structuredOutput: structuredOutputResponse));
    _afterTurnCompletion();
  }

  /// Completes the current turn with [error].
  void completeError(Object error, [StackTrace? stackTrace]) {
    final completer = _turnCompleter;
    if (completer == null || completer.isCompleted) {
      return;
    }
    completer.completeError(error, stackTrace);
    _afterTurnCompletion();
  }

  /// Alias for [completeError] kept for compatibility with existing tests.
  void completeFail(Object error, [StackTrace? stackTrace]) {
    completeError(error, stackTrace);
  }

  /// Closes the events stream without marking the harness disposed.
  Future<void> closeEvents() async {
    if (!_eventsController.isClosed) {
      await _eventsController.close();
    }
  }

  void _afterTurnCompletion() {
    if (_autoTransitionState) {
      _state = WorkerState.idle;
    }
    _turnInvokedCompleter = Completer<void>();
  }
}
