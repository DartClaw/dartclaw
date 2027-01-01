part of 'turn_runner.dart';

extension TurnRunnerExecution on TurnRunner {
  Future<Map<String, dynamic>?> _beginSessionAccounting(
    String sessionId,
    String turnId,
    String provider,
    String agent,
  ) async {
    final session = await _sessions?.getSession(sessionId);
    final durable = (session?.retention ?? ConversationRetention.durable).isDurable;
    if (_usageTracker case final tracker? when tracker.hosted) {
      return tracker.admit(
        turnId,
        timestamp: DateTime.now(),
        sessionId: durable ? sessionId : null,
        agentName: agent,
        provider: provider,
      );
    }
    final kv = _kv;
    if (kv == null || !durable) return null;
    final key = 'session_cost:$sessionId';
    final raw = await kv.get(key);
    final before = raw == null ? <String, dynamic>{} : jsonDecode(raw) as Map<String, dynamic>;
    final pending = <String, dynamic>{...before, 'pending_accounting_turn_id': turnId};
    if (before['pending_accounting_turn_id'] != null) pending['token_usage_complete'] = false;
    try {
      await kv.set(key, jsonEncode(pending));
    } catch (_) {
      throw const AccountingPersistenceException();
    }
    return before;
  }

  TurnResult _normalizeTurnUsage(
    String sessionId,
    TurnResult result,
    Map<String, dynamic>? before, {
    required bool resumed,
  }) {
    final snapshot = result.claudeUsageSnapshot;
    if (snapshot == null) return result;
    final prior = before == null
        ? _processUsageBaselines[sessionId]
        : ClaudeUsageSnapshot.fromJson(before['claude_native_snapshot']);
    final baselineMissing = before != null && before['pending_accounting_turn_id'] != null;
    final noEarlierTurn = before == null ? !_processUsageSeen.contains(sessionId) : before.isEmpty;
    final canStartFresh =
        !resumed &&
        !baselineMissing &&
        (noEarlierTurn || (prior != null && prior.nativeSessionId != snapshot.nativeSessionId));
    final comparable = prior != null && prior.nativeSessionId == snapshot.nativeSessionId && !baselineMissing;
    var complete = canStartFresh || comparable;
    var input = 0;
    var output = 0;
    var cacheRead = 0;
    var cacheWrite = 0;
    double? cost;
    if (complete) {
      for (final entry in snapshot.models.entries) {
        final old = comparable ? prior.models[entry.key] : null;
        final value = entry.value;
        final nextInput = value.input - (old?.input ?? 0);
        final nextOutput = value.output - (old?.output ?? 0);
        final nextRead = value.cacheRead - (old?.cacheRead ?? 0);
        final nextWrite = value.cacheWrite - (old?.cacheWrite ?? 0);
        if (nextInput < 0 || nextOutput < 0 || nextRead < 0 || nextWrite < 0) {
          complete = false;
          break;
        }
        input += nextInput;
        output += nextOutput;
        cacheRead += nextRead;
        cacheWrite += nextWrite;
      }
      if (comparable && prior.models.keys.any((key) => !snapshot.models.containsKey(key))) complete = false;
      final currentCost = snapshot.totalCostUsd;
      final previousCost = comparable ? prior.totalCostUsd : 0.0;
      if (currentCost != null && previousCost != null && currentCost >= previousCost) {
        cost = currentCost - previousCost;
      }
    }
    if (!complete) {
      input = result.inputTokens;
      output = result.outputTokens;
      cacheRead = result.cacheReadTokens;
      cacheWrite = result.cacheWriteTokens;
      cost = null;
    }
    return TurnResult(
      finalText: result.finalText,
      stopReason: result.stopReason,
      error: result.error,
      costUsd: cost,
      sessionTitle: result.sessionTitle,
      providerSessionId: result.providerSessionId,
      structuredOutput: result.structuredOutput,
      inputTokens: input,
      outputTokens: output,
      cacheReadTokens: cacheRead,
      cacheWriteTokens: cacheWrite,
      tokenUsageComplete: complete && _kv != null,
      claudeUsageSnapshot: snapshot,
    );
  }

  TurnResult _withTokenCompleteness(TurnResult result, bool complete) => TurnResult(
    finalText: result.finalText,
    stopReason: result.stopReason,
    error: result.error,
    costUsd: result.costUsd,
    sessionTitle: result.sessionTitle,
    providerSessionId: result.providerSessionId,
    structuredOutput: result.structuredOutput,
    inputTokens: result.inputTokens,
    outputTokens: result.outputTokens,
    cacheReadTokens: result.cacheReadTokens,
    cacheWriteTokens: result.cacheWriteTokens,
    tokenUsageComplete: complete,
    claudeUsageSnapshot: result.claudeUsageSnapshot,
  );

  /// Whether [turnId] is still tracked as externally completed. Should be false
  /// once `executeTurn` has exited via any path – used to assert no leak.
  @visibleForTesting
  bool tracksExternalCompletion(String turnId) => _externallyCompletedTurns.contains(turnId);

  Future<String> _buildSystemPrompt(String sessionId, ConversationMemoryAudience audience) async {
    final turnContext = _activeTurns[sessionId];
    final override = turnContext?.systemPromptOverride;
    if (override != null && override.trim().isNotEmpty) {
      return override;
    }

    final effectiveBehavior = turnContext?.behaviorOverride ?? _behavior;
    final scope = turnContext?.promptScope ?? PromptScope.restricted;
    final provenance = await effectiveBehavior.promptProvenance(
      scope: scope,
      includeAppendFile: _worker.promptStrategy == PromptStrategy.append,
      includePrivateMemory: audience.canReadPrivateCorpus,
    );
    if (turnContext != null) _promptProvenance[turnContext.turnId] = provenance;

    if (_worker.promptStrategy == PromptStrategy.append) {
      return effectiveBehavior.composeStaticPrompt(
        scope: scope,
        includePrivateMemory: audience.canReadPrivateCorpus,
        includeOnboarding: turnContext?.isHumanInput ?? false,
        origin: turnContext?.origin,
      );
    }

    final behaviorPrompt = await effectiveBehavior.composeSystemPrompt(
      scope: scope,
      includePrivateMemory: audience.canReadPrivateCorpus,
      includeOnboarding: turnContext?.isHumanInput ?? false,
      origin: turnContext?.origin,
    );

    final agentsContent = await effectiveBehavior.composeAppendPrompt(scope: scope);
    if (agentsContent.isEmpty) return behaviorPrompt;
    return '$behaviorPrompt\n\n$agentsContent';
  }

  Future<void> _runTurn({
    required String sessionId,
    required String turnId,
    required List<Map<String, dynamic>> messages,
    String? source,
    LogicalAgentResponseCheck? checkResponse,
  }) async {
    return LogContext.runWith(
      () => _runTurnInner(
        sessionId: sessionId,
        turnId: turnId,
        messages: messages,
        source: source,
        checkResponse: checkResponse,
      ),
      sessionId: sessionId,
      turnId: turnId,
    );
  }

  Future<void> _runTurnAndSettle({
    required String sessionId,
    required String turnId,
    required List<Map<String, dynamic>> messages,
    String? source,
    LogicalAgentResponseCheck? checkResponse,
  }) async {
    Object? settlementError;
    StackTrace? settlementStackTrace;
    try {
      await _runTurn(
        sessionId: sessionId,
        turnId: turnId,
        messages: messages,
        source: source,
        checkResponse: checkResponse,
      );
    } catch (error, stackTrace) {
      settlementError = error;
      settlementStackTrace = stackTrace;
    }
    try {
      await _awaitAcceptedCancelRecovery(sessionId);
    } catch (error, stackTrace) {
      settlementError ??= error;
      settlementStackTrace ??= stackTrace;
    }
    if (settlementError != null) _isReusable = false;
    _completeExecutionSettlement(turnId, error: settlementError, stackTrace: settlementStackTrace);
  }

  void _completeExecutionSettlement(String turnId, {Object? error, StackTrace? stackTrace}) {
    _externallyAdmittedTurns.remove(turnId);
    final pending = _executionSettledPending[turnId]?.completer;
    if (pending == null || pending.isCompleted) return;
    if (error == null) {
      pending.complete();
    } else {
      pending.completeError(error, stackTrace);
    }
  }

  Future<void> _trackSessionUsage(
    String sessionId,
    String turnId,
    TurnResult result,
    String provider,
    Map<String, dynamic>? before,
  ) async {
    final kv = _kv;
    if (kv != null && before != null) {
      if (_usageTracker?.hosted != true) {
        await UsageTracker.writeSessionCost(
          kv,
          sessionId,
          turnId,
          result,
          provider,
          before,
          reportsCost: _worker.supportsCostReporting,
        );
      }
    } else if (result.claudeUsageSnapshot case final snapshot?) {
      _processUsageSeen.add(sessionId);
      _processUsageBaselines[sessionId] = snapshot;
    } else if (provider == 'claude') {
      _processUsageSeen.add(sessionId);
      _processUsageBaselines.remove(sessionId);
    }
  }
}
