part of 'turn_runner.dart';

typedef CompactionObservationWriter = Future<CompactionCaptureStatus> Function(
  Session session,
  TurnContext? turn,
  String text,
  String sourceEvent,
  bool Function() stillAllowed,
);

final class _ProviderContextState(final String id) {
  bool warned = false;
  bool captureAttempted = false;
  String? savedAnswer;
  bool pending = false;
}

extension _TurnRunnerContext on TurnRunner {
  Future<SessionContextTelemetry> _publishContextReading(
    String sessionId,
    String? turnId,
    ContextReadingBridgeEvent? reading, {
    _ProviderContextState? context,
  }) async {
    final used = reading?.usedTokens;
    final window = reading?.windowTokens;
    final measured = used != null && used >= 0 && window != null && window > 0;
    final provenance = _promptProvenance[turnId];
    final telemetry = SessionContextTelemetry(
      sessionId: sessionId,
      source: providerId,
      observedAt: DateTime.now().toUtc(),
      availability: measured ? ContextMeasurementAvailability.measured : ContextMeasurementAvailability.unavailable,
      usedTokens: measured ? used : null,
      contextWindowTokens: measured ? window : null,
      contextId: context?.id,
      behaviorFiles: provenance?.files ?? const [],
      memoryContributed: provenance?.memoryContributed ?? false,
    );
    try {
      await _contextTelemetryObserver?.call(telemetry);
    } catch (error) {
      TurnRunner._log.warning('Context telemetry could not be published for $sessionId', error);
    }
    return telemetry;
  }

  void _warnOnContext(SessionContextTelemetry reading, _ProviderContextState context) {
    if (context.warned || !_contextMonitor.shouldWarn(reading)) return;
    context.warned = true;
    final percent = reading.usagePercent;
    _sseBroadcast?.broadcast('context_warning', {
      'sessionId': reading.sessionId,
      'contextId': context.id,
      'observedAt': reading.observedAt.toIso8601String(),
      'usagePercent': percent,
      'message': 'Context window $percent% used — consider starting a new session or saving context to memory.',
    });
  }

  void _reportContextCapture(
    String sessionId,
    _ProviderContextState context,
    String trigger,
    CompactionCaptureStatus status,
  ) {
    _eventBus?.fire(
      CompactionCaptureEvent(
        sessionId: sessionId,
        contextId: context.id,
        trigger: trigger,
        timestamp: DateTime.now(),
        status: status,
      ),
    );
    TurnRunner._log.info(
      'Context capture: session=$sessionId, context=${context.id}, trigger=$trigger, status=${status.name}',
    );
  }

  Future<void> _captureContext(
    String sessionId,
    String turnId,
    _ProviderAdmission? admitted,
    _ProviderContextState context,
    String trigger, {
    String? finalAnswerId,
  }) async {
    if (context.pending || context.captureAttempted) return;
    context.captureAttempted = true;
    context.pending = true;
    final writer = _writeCompactionObservation;
    final turn = _activeTurns[sessionId];
    var status = CompactionCaptureStatus.skipped;
    bool stillAllowed() =>
        _activeTurns[sessionId]?.turnId == turnId &&
        !_cancelledTurns.contains(turnId) &&
        !_externallyCompletedTurns.contains(turnId) &&
        admitted?.policyScope == _currentProviderPolicyScope(turn?.agentName);

    try {
      if (admitted == null ||
          !ConversationMemoryAudience.resolve(admitted.session, turn?.provenance).canWritePrivateCorpus) {
        return;
      }
      status = CompactionCaptureStatus.unavailable;
      final approvedAnswers = {for (final pair in admitted.exchanges) pair.answer.id, ?finalAnswerId};
      final originals = await _messages.getMessages(sessionId);
      final recent = selectAdmittedExchanges(originals).reversed
          .where((pair) => approvedAnswers.contains(pair.answer.id))
          .take(6)
          .toList();
      if (writer == null || recent.isEmpty) return;

      final answerId = recent.first.answer.id;
      final live = await _sessions?.getConversationState(sessionId);
      if (context.savedAnswer == answerId ||
          live?.lifetime != admitted.lifetime ||
          live?.clearing == true ||
          !stillAllowed()) {
        status = CompactionCaptureStatus.skipped;
        return;
      }

      final body = StringBuffer('Pre-compaction conversation context ($trigger):');
      for (final exchange in recent.reversed) {
        for (final original in [exchange.request, exchange.answer]) {
          final content = _redactor?.redact(original.content) ?? original.content;
          body.write('\n[${original.role} ${original.id}] $content');
        }
      }
      status = await writer(
        admitted.session,
        turn,
        truncateUtf8Bytes(body.toString(), 32 * 1024),
        'pre-compact:$answerId',
        stillAllowed,
      );
      if (status == CompactionCaptureStatus.saved) context.savedAnswer = answerId;
    } catch (_) {
      status = CompactionCaptureStatus.failed;
    } finally {
      context.pending = false;
      _reportContextCapture(sessionId, context, trigger, status);
    }
  }
}
