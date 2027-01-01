part of 'turn_runner.dart';

/// A stream fault – a bounded-output kill or an undecodable provider stream –
/// is the provider failure a caller must be able to tell apart from an ordinary
/// crash, so its description survives the otherwise opaque failure message.
///
/// A turn that outran its wall-clock budget is the same kind of thing: the
/// remedy is a budget, not a retry, and reading the generic message left a live
/// investigation reconstructing the cause from raw harness logs.
String _turnFailureMessage(Object error) => switch (error) {
  AccountingPersistenceException() => error.toString(),
  UnsupportedHarnessCapabilityException() => error.toString(),
  _ProviderResumeRefused() => error.message,
  ProcessOutputLimitException() => error.message,
  ProcessStreamException() => error.message,
  TimeoutException() => error.message ?? 'Turn timed out',
  _ => 'Turn execution failed',
};

final class AccountingPersistenceException implements Exception {
  const new();

  @override
  String toString() => 'Accounting persistence failed before provider dispatch';
}

extension _TurnRunnerExecutionLoop on TurnRunner {
  Future<void> _runTurnInner({
    required String sessionId,
    required String turnId,
    required List<Map<String, dynamic>> messages,
    String? source,
    LogicalAgentResponseCheck? checkResponse,
  }) async {
    final buffer = StringBuffer();
    final stopwatch = Stopwatch()..start();
    final turnPolicy = _activeTurns[sessionId];
    _installTurnPolicy(
      sessionId,
      turnId,
      turnPolicy?.allowedTools,
      turnPolicy?.readOnly ?? false,
      // Admits Claude's schema-submission tool names only. A Codex turn now
      // carries a schema too, and must not flip it.
      allowClaudeStructuredOutput: turnPolicy?.outputSchema != null && _worker.supportsStructuredOutput,
    );
    var progressTextLength = 0;
    TurnLivenessTracker? runtimeWait;
    final pendingApprovalIds = <String>{};
    var outstandingBackgroundTasks = 0;

    late final TurnToolHookCallbackHandler toolHooks;

    void recordActivity(TurnWaitReason reason) {
      runtimeWait?.recordActivity(
        pendingApprovalIds.isEmpty ? reason : TurnWaitReason.toolApproval,
        workInFlight: toolHooks.pendingToolCallCount > 0 || outstandingBackgroundTasks > 0,
      );
    }

    TurnProgressSnapshot buildSnapshot() => TurnProgressSnapshot(
      elapsed: stopwatch.elapsed,
      toolCallCount: toolHooks.toolCallCount,
      lastToolName: toolHooks.lastToolName,
      textLength: progressTextLength,
    );
    toolHooks = TurnToolHookCallbackHandler(
      sessionId: sessionId,
      turnId: turnId,
      governanceEnforcer: _governanceEnforcer,
      provenance: turnPolicy?.provenance,
      taskId: turnPolicy?.taskId,
      resetService: _resetService,
      recordProgress: () => recordActivity(TurnWaitReason.unknown),
      loopAction: _loopAction,
      buildSnapshot: buildSnapshot,
      emitProgressEvent: _progressController.add,
      redactor: _redactor,
      onLoopAbort: (detection) {
        _loopDetectedTurns[turnId] = detection;
        unawaited(cancelTurnById(sessionId, turnId, TurnCancelReason.automationCancel, enforceCanCancel: false));
      },
    );
    _turnToolHooks[turnId] = toolHooks;
    _turnProgressSnapshots[sessionId] = buildSnapshot;

    String? userMessageFull;
    String? admittedRequestId;
    String? channelReplayScope;
    if (messages.isNotEmpty) {
      final last = messages.last;
      if (last['role'] == 'user') {
        userMessageFull = last['content'] as String?;
        admittedRequestId = last[admittedRequestIdKey] as String?;
        channelReplayScope = last[channelReplayScopeKey] as String?;
      }
    }

    turnPolicy?.admittedRequestId = admittedRequestId;
    int? admittedLifetime;
    _ProviderAdmission? continuity;
    var context = _ProviderContextState(turnId);
    ContextReadingBridgeEvent? observedReading;
    var providerActive = false;
    var nativeStarted = false;
    final starts = <String?>{};
    final boundaries = <String?>{};
    Future<void>? pendingCapture;
    Future<SessionContextTelemetry>? initialProjection;
    final owner = PostgresInterlock.current;
    final eventSub = _worker.events.listen((event) {
      if (owner != null && !owner.canDispatch) return;
      if (channelReplayScope != null &&
          _currentChannelReplayScope != null &&
          channelReplayGrantFor(turnPolicy?.provenance) != channelReplayScope) {
        return;
      }
      if (event is DeltaEvent) {
        buffer.write(event.text);
        recordActivity(TurnWaitReason.unknown);
        _resetService?.touchActivity(sessionId);
        progressTextLength += event.text.length;
        _progressController.add(TextDeltaProgressEvent(snapshot: buildSnapshot(), text: event.text));
      } else if (event is ToolUseEvent) {
        toolHooks.handleToolUse(event);
        _enqueueToolHistoryEvent(sessionId, turnId, event);
      } else if (event is ToolResultEvent) {
        toolHooks.handleToolResult(event);
        _enqueueToolHistoryEvent(sessionId, turnId, event);
      } else if (event is ToolApprovalWaitEvent) {
        pendingApprovalIds.add(event.requestId);
        recordActivity(TurnWaitReason.toolApproval);
        if (event.operatorActionable) {
          unawaited(_publishToolApprovalRequest(sessionId: sessionId, turnId: turnId, event: event));
        }
      } else if (event is ToolApprovalResolvedEvent) {
        pendingApprovalIds.remove(event.requestId);
        recordActivity(TurnWaitReason.unknown);
        if (event.approved != null) {
          unawaited(
            _toolApprovalClosed?.call(sessionId, turnId, event.requestId, event.approved!, event.expired) ??
                Future<void>.value(),
          );
        }
      } else if (event is ProviderProgressBridgeEvent) {
        recordActivity(TurnWaitReason.providerTurn);
        _resetService?.touchActivity(sessionId);
        _progressController.add(ProviderProgressEvent(snapshot: buildSnapshot(), kind: event.kind, text: event.text));
      } else if (event is BackgroundTasksOutstandingEvent) {
        outstandingBackgroundTasks = event.count;
        recordActivity(TurnWaitReason.providerTurn);
      } else if (event is SystemInitEvent) {
        recordActivity(TurnWaitReason.unknown);
      } else if (providerActive && _activeTurns[sessionId]?.turnId == turnId) {
        switch (event) {
          case ProviderContextStartedEvent(:final reused):
            context = (reused ? continuity?.previousObservation : null) ?? _ProviderContextState(turnId);
            if (!reused) initialProjection = _publishContextReading(sessionId, turnId, null);
          case ContextReadingBridgeEvent():
            observedReading = event;
          case CompactionStartingBridgeEvent(:final id, :final trigger) when starts.add(id):
            if (_worker.supportsPreCompactHook) {
              nativeStarted = true;
              boundaries.remove(null);
              final capture = _captureContext(sessionId, turnId, continuity, context, trigger);
              pendingCapture = Future.wait([?pendingCapture, capture]);
            }
            _eventBus?.fire(
              CompactionStartingEvent(
                sessionId: sessionId,
                contextId: context.id,
                trigger: trigger,
                timestamp: DateTime.now(),
              ),
            );
          case CompactionCompletedBridgeEvent(:final id, :final trigger, :final preTokens, :final postTokens)
              when boundaries.add(id):
            if (_worker.supportsPreCompactHook && !nativeStarted) {
              _reportContextCapture(sessionId, context, trigger, CompactionCaptureStatus.unavailable);
            }
            nativeStarted = false;
            context.captureAttempted = false;
            observedReading = null;
            _eventBus?.fire(
              CompactionCompletedEvent(
                sessionId: sessionId,
                contextId: context.id,
                taskId: turnPolicy?.taskId,
                trigger: trigger,
                preTokens: preTokens,
                postTokens: postTokens,
                timestamp: DateTime.now(),
              ),
            );
          default:
            break;
        }
      }
    });

    final workflowGrant = messages.lastOrNull?[workflowContinuityGrantKey] as String?;
    TurnOutcome? outcome;
    var providerDispatched = false;
    var providerCompleted = false;
    var settlingOriginal = false;
    ConversationMemoryAudience? audience;
    Timer? statusTickTimer;
    Timer? turnTimeoutTimer;
    try {
      try {
        final turnCtx = _activeTurns[sessionId];
        final session = await _sessions?.getSession(sessionId);
        final durable =
            admittedRequestId != null && session?.retention.isDurable == true && _messages.conversations != null;
        if (durable) {
          admittedLifetime = turnCtx?.admittedLifetime = await _messages.conversations!.currentLifetime(sessionId);
        }
        audience = ConversationMemoryAudience.resolve(session, turnCtx?.provenance);
        final guardOutcome = await _guardEvaluator.evaluateMessageReceived(
          turnId: turnId,
          sessionId: sessionId,
          source: source,
          userMessageFull: userMessageFull,
          admittedRequestId: admittedRequestId,
          recordPrivateError: audience.canWritePrivateCorpus,
        );
        if (guardOutcome != null) {
          outcome = guardOutcome;
          return;
        }

        final systemPrompt = await _buildSystemPrompt(sessionId, audience);
        await _awaitAcceptedCancelRecovery(sessionId);
        if (_externallyCompletedTurns.contains(turnId)) {
          outcome = TurnOutcome(
            turnId: turnId,
            sessionId: sessionId,
            status: TurnStatus.cancelled,
            completedAt: DateTime.now(),
          );
          return;
        }
        continuity = await _prepareProviderInput(
          session: session,
          sessionId: sessionId,
          turn: turnCtx,
          requestId: admittedRequestId,
          audience: audience,
          channelScope: channelReplayScope,
          systemPrompt: systemPrompt,
          workflowGrant: workflowGrant,
        );
        TurnRunner._log.info('Turn start: session=$sessionId, turn=$turnId, provider=$providerId');
        statusTickTimer = _statusTickInterval > Duration.zero
            ? Timer.periodic(_statusTickInterval, (_) {
                _progressController.add(StatusTickProgressEvent(snapshot: buildSnapshot()));
              })
            : null;
        final effectiveTurnTimeout = turnCtx?.turnTimeout ?? _turnLimits.turnTimeout;
        final effectiveStallTimeout =
            effectiveTurnTimeout > Duration.zero && effectiveTurnTimeout <= _turnLimits.stallTimeout
            ? Duration.zero
            : _turnLimits.stallTimeout;
        runtimeWait = TurnLivenessTracker(
          stallTimeout: effectiveStallTimeout,
          timerFactory: _livenessTimerFactory,
          now: _livenessNow,
          initialReason: TurnWaitReason.unknown,
          onWaiting: () => _emitWaitState(sessionId, TurnWaitState.waiting),
          onStuck: () => _emitWaitState(sessionId, TurnWaitState.stuck),
          onStall: (budget) => _handleTurnStall(sessionId: sessionId, turnId: turnId, stallTimeout: budget),
        );
        _runtimeWaits[sessionId] = runtimeWait;
        if (effectiveTurnTimeout > Duration.zero) {
          turnTimeoutTimer = _livenessTimerFactory(
            effectiveTurnTimeout,
            () => _handleTurnTimeout(sessionId: sessionId, turnId: turnId, turnTimeout: effectiveTurnTimeout),
          );
        }
        late final TurnResult result;
        ProviderTurnInput? providerInput;
        try {
          final agent = turnCtx?.agentName ?? 'main';
          late final Map<String, dynamic>? accountingBefore;
          final TurnResult providerResult;
          try {
            void requireDispatchAuthority() {
              if (_externallyCompletedTurns.contains(turnId)) {
                throw StateError('Turn cancelled before provider dispatch');
              }
              PostgresInterlock.current?.checkAdmission();
              _requireCurrentChannelReplayGrant(turnCtx?.provenance, channelReplayScope, sessionId);
              _requireCurrentProviderAdmission(continuity, turnCtx, sessionId);
            }

            requireDispatchAuthority();
            final prior = switch (continuity) {
              final admission? => await _recoverHistory(admission, turnCtx, turnId, channelReplayScope, workflowGrant),
              _ => null,
            };

            if (_worker case final HarnessTurnContextSink sink) {
              final allowOperatorApproval =
                  turnCtx?.isHumanInput == true &&
                  source == 'web' &&
                  (session?.type == SessionType.user || session?.type == SessionType.main);
              sink.setTurnContext(
                HarnessTurnContext(
                  sessionId: sessionId,
                  turnId: turnId,
                  source: source,
                  agentName: turnCtx?.agentName ?? 'main',
                  turnTimeout: effectiveTurnTimeout > Duration.zero
                      ? effectiveTurnTimeout + const Duration(seconds: 60)
                      : Duration.zero,
                  allowOperatorApproval: allowOperatorApproval,
                  provenance: turnCtx?.provenance,
                  taskId: turnCtx?.taskId,
                  // Recovery also checks lifetime and generation after asynchronous startup.
                  verifyBeforeDispatch: () async {
                    if (prior?.verifyBeforeDispatch case final verify?) await verify();
                    requireDispatchAuthority();
                  },
                ),
              );
            }
            requireDispatchAuthority();
            // Only dispatch history that can be included in the coverage proof.
            final providerMessages = switch (prior) {
              final history? => [...history.messages, messages.last],
              null when admittedRequestId != null => [messages.last],
              null => messages,
            };
            accountingBefore = await _beginSessionAccounting(sessionId, turnId, providerId, agent);
            requireDispatchAuthority();
            if (durable) {
              await _messages.conversations?.claimProvider(
                sessionId,
                turnId,
                admittedRequestId,
                _continuityHash([
                  providerId,
                  agent,
                  turnCtx?.model,
                  turnCtx?.directory,
                  turnCtx?.effort,
                  channelReplayScope,
                  workflowGrant,
                ]),
              );
              requireDispatchAuthority();
            }
            providerActive = true;
            providerDispatched = true;
            providerResult = await _worker.turn(
              sessionId: sessionId,
              agentId: TurnRunner._harnessAgentId(turnCtx?.agentName),
              messages: providerMessages.map(_frameProviderSpeaker).toList(),
              systemPrompt: systemPrompt,
              directory: turnCtx?.directory,
              model: turnCtx?.model,
              effort: turnCtx?.effort,
              maxTurns: turnCtx?.maxTurns,
              outputSchema: turnCtx?.outputSchema,
              providerSessionId: turnCtx?.providerSessionId,
              requestProviderSessionResume: turnCtx?.requestProviderSessionResume ?? false,
            );
          } finally {
            // Adapters stop accepting provider frames at completion. Drain their queued
            // bridge events before sealing this turn's reading and compaction metadata.
            if (providerActive) await Future<void>(() {});
            providerActive = false;
            if (_worker case final HarnessTurnContextSink sink) sink.setTurnContext(null);
          }
          PostgresInterlock.current?.checkAdmission();
          // A lost Reader after provider success withholds the answer but does not undo a completed revision.
          providerCompleted = !providerResult.isError && !providerResult.isCancelled;
          _requireCurrentChannelReplayGrant(turnCtx?.provenance, channelReplayScope, sessionId);
          providerInput = providerResult.providerInput;
          var measuredResult = _normalizeTurnUsage(
            sessionId,
            providerResult,
            accountingBefore,
            resumed: turnCtx?.providerSessionId != null,
          );
          try {
            if (_usageTracker case final meter? when meter.hosted) {
              await meter.record(
                UsageEvent(
                  timestamp: DateTime.now(),
                  sessionId: sessionId,
                  agentName: agent,
                  inputTokens: measuredResult.inputTokens,
                  outputTokens: measuredResult.outputTokens,
                  tokenUsageComplete: measuredResult.tokenUsageComplete,
                  durationMs: stopwatch.elapsedMilliseconds,
                ),
                attemptId: turnId,
                result: measuredResult,
                reportsCost: _worker.supportsCostReporting,
              );
            }
            await _trackSessionUsage(sessionId, turnId, measuredResult, providerId, accountingBefore);
          } catch (e) {
            TurnRunner._log.warning('Failed to persist turn usage', e);
            measuredResult = _withTokenCompleteness(measuredResult, false);
          }
          result = measuredResult;
        } finally {
          _postProviderTurns.add(turnId);
          runtimeWait.dispose();
          runtimeWait = null;
          _runtimeWaits.remove(sessionId);
          turnTimeoutTimer?.cancel();
        }
        if (_externallyCompletedTurns.remove(turnId)) {
          outcome = TurnOutcome(
            turnId: turnId,
            sessionId: sessionId,
            status: TurnStatus.cancelled,
            completedAt: DateTime.now(),
          );
          return;
        }
        final accumulated = buffer.toString();
        toolHooks.finalizePendingToolCalls();
        stopwatch.stop();
        TurnRunner._log.info(
          'Turn complete: session=$sessionId, turn=$turnId, '
          'provider=$providerId, ${stopwatch.elapsedMilliseconds}ms, '
          'tools=${toolHooks.toolCallCount}, text=${accumulated.length} chars',
        );
        final cacheReadTokens = _worker.supportsCachedTokens ? result.cacheReadTokens : 0;
        final cacheWriteTokens = _worker.supportsCachedTokens ? result.cacheWriteTokens : 0;

        await initialProjection;
        final tracker = _usageTracker;
        if (tracker != null) {
          final turnCtx = _activeTurns[sessionId];
          final inputTokens = result.inputTokens;
          final outputTokens = result.outputTokens;
          final durationMs = turnCtx != null ? DateTime.now().difference(turnCtx.startedAt).inMilliseconds : 0;
          if (!tracker.hosted) {
            unawaited(
              tracker
                  .record(
                    UsageEvent(
                      timestamp: DateTime.now(),
                      sessionId: sessionId,
                      agentName: turnCtx?.agentName ?? 'main',
                      inputTokens: inputTokens,
                      outputTokens: outputTokens,
                      tokenUsageComplete: result.tokenUsageComplete,
                      durationMs: durationMs,
                    ),
                  )
                  .catchError((Object e) {
                    TurnRunner._log.fine('Failed to record usage', e);
                  }),
            );
          }

          // Post-hoc token velocity check (Mechanism 2).
          try {
            _governanceEnforcer.recordTokensAndCheckVelocity(
              sessionId,
              inputTokens + outputTokens,
              provenance: turnCtx?.provenance,
              taskId: turnCtx?.taskId,
            );
            // Velocity detection post-hoc: fire warn event even in abort mode
            // (tokens already spent). Next pre-turn check will abort if still over.
          } catch (e) {
            TurnRunner._log.fine('Loop velocity check failed (non-fatal): $e');
          }
        }

        if (result.isError) {
          final rawProviderError = result.error;
          final providerError = rawProviderError != null && rawProviderError.trim().isNotEmpty
              ? rawProviderError.trim()
              : 'Provider turn failed';
          final sendOutcome = await _guardEvaluator.evaluateBeforeAgentSend(
            turnId: turnId,
            sessionId: sessionId,
            admittedRequestId: admittedRequestId,
            accumulated: providerError,
            recordPrivateError: audience.canWritePrivateCorpus,
            toolCalls: List.unmodifiable(toolHooks.completedToolCalls),
            toolCallCount: toolHooks.toolCallCount,
            failedToolCallCount: toolHooks.failedToolCallCount,
          );
          if (sendOutcome != null) {
            outcome = sendOutcome;
            return;
          }
          final redactedProviderError = _redactor?.redact(providerError) ?? providerError;
          await TurnCompletion.persistFailure(
            _messages,
            expectedLifetime: admittedLifetime,
            sessionId: sessionId,
            requestId: admittedRequestId,
            turnId: turnId,
            status: TurnStatus.failed,
            content: redactedProviderError,
          );
          await _sessions?.touchUpdatedAt(sessionId);
          outcome = TurnOutcome(
            turnId: turnId,
            sessionId: sessionId,
            status: TurnStatus.failed,
            errorMessage: redactedProviderError,
            inputTokens: result.inputTokens,
            tokenUsageComplete: result.tokenUsageComplete,
            outputTokens: result.outputTokens,
            cacheReadTokens: cacheReadTokens,
            cacheWriteTokens: cacheWriteTokens,
            turnDuration: stopwatch.elapsed,
            toolCalls: List.unmodifiable(toolHooks.completedToolCalls),
            toolCallCount: toolHooks.toolCallCount,
            failedToolCallCount: toolHooks.failedToolCallCount,
            completedAt: DateTime.now(),
          );
          return;
        }

        // The provider's own final text wins over the delta stream when it
        // reports one: a turn that completes several agent messages streams
        // their deltas interleaved, so the accumulation is not the answer.
        final streamedOrFinal = result.finalText ?? accumulated;
        final responseContent = result.structuredOutput == null || result.isCancelled
            ? streamedOrFinal
            : jsonEncode(result.structuredOutput);
        if (responseContent.isNotEmpty) {
          final sendOutcome = await _guardEvaluator.evaluateBeforeAgentSend(
            turnId: turnId,
            sessionId: sessionId,
            admittedRequestId: admittedRequestId,
            accumulated: responseContent,
            recordPrivateError: audience.canWritePrivateCorpus,
            toolCalls: List.unmodifiable(toolHooks.completedToolCalls),
            toolCallCount: toolHooks.toolCallCount,
            failedToolCallCount: toolHooks.failedToolCallCount,
          );
          if (sendOutcome != null) {
            outcome = sendOutcome;
            return;
          }
        }

        if (result.isCancelled) {
          if (admittedRequestId != null && _messages.conversations != null) {
            await TurnCompletion.persistFailure(
              _messages,
              expectedLifetime: admittedLifetime,
              sessionId: sessionId,
              requestId: admittedRequestId,
              turnId: turnId,
              status: TurnStatus.cancelled,
              content: '[Turn cancelled]',
            );
          }
          outcome = TurnOutcome(
            turnId: turnId,
            sessionId: sessionId,
            status: TurnStatus.cancelled,
            inputTokens: result.inputTokens,
            tokenUsageComplete: result.tokenUsageComplete,
            outputTokens: result.outputTokens,
            cacheReadTokens: cacheReadTokens,
            cacheWriteTokens: cacheWriteTokens,
            turnDuration: stopwatch.elapsed,
            toolCalls: List.unmodifiable(toolHooks.completedToolCalls),
            toolCallCount: toolHooks.toolCallCount,
            failedToolCallCount: toolHooks.failedToolCallCount,
            completedAt: DateTime.now(),
          );
          return;
        }

        final persistedResponse = _redactor?.redact(responseContent) ?? responseContent;
        final refusal = await checkResponse?.call(persistedResponse);
        // A failed recency write must leave no assistant original marked as completed.
        await _sessions?.touchUpdatedAt(sessionId);
        settlingOriginal = _messages.conversations != null;
        _requireCurrentChannelReplayGrant(turnCtx?.provenance, channelReplayScope, sessionId);
        final original = refusal == null
            ? await TurnCompletion.persistSuccess(
                _messages,
                expectedLifetime: admittedLifetime,
                sessionId: sessionId,
                requestId: admittedRequestId,
                turnId: turnId,
                answer: persistedResponse,
                channelReplayScope: channelReplayScope,
                workflowGrant: workflowGrant,
              )
            : await TurnCompletion.persistFailure(
                _messages,
                expectedLifetime: admittedLifetime,
                sessionId: sessionId,
                requestId: admittedRequestId,
                turnId: turnId,
                status: TurnStatus.failed,
                content: refusal.content,
              );
        final reusableHandle = refusal == null && persistedResponse == responseContent
            ? await _settleProviderInput(continuity, original, providerInput, result.providerSessionId, context)
            : null;
        final reading = await _publishContextReading(
          sessionId,
          turnId,
          hasLiveContext(sessionId, context.id) ? observedReading : null,
          context: context,
        );
        _warnOnContext(reading, context);
        _requireCurrentChannelReplayGrant(turnCtx?.provenance, channelReplayScope, sessionId);
        outcome = TurnOutcome(
          turnId: turnId,
          sessionId: sessionId,
          status: refusal == null ? TurnStatus.completed : TurnStatus.failed,
          errorMessage: refusal?.error,
          responseRefused: refusal != null,
          responseText: refusal == null ? persistedResponse : null,
          structuredOutput: refusal == null ? result.structuredOutput : null,
          providerSessionId: reusableHandle,
          inputTokens: result.inputTokens,
          tokenUsageComplete: result.tokenUsageComplete,
          outputTokens: result.outputTokens,
          cacheReadTokens: cacheReadTokens,
          cacheWriteTokens: cacheWriteTokens,
          turnDuration: stopwatch.elapsed,
          toolCalls: List.unmodifiable(toolHooks.completedToolCalls),
          toolCallCount: toolHooks.toolCallCount,
          failedToolCallCount: toolHooks.failedToolCallCount,
          completedAt: DateTime.now(),
        );

        if (refusal != null) return;

        try {
          await _appendDailyLog(
            sessionId: sessionId,
            source: source,
            audience: audience,
            turnId: turnId,
            userMessage: userMessageFull,
            admittedRequestId: admittedRequestId,
            toolEvents: toolHooks.toolEvents,
            toolEventCount: toolHooks.toolCallCount,
            result: responseContent,
          );
        } catch (e) {
          TurnRunner._log.warning('Failed to write daily log', e);
        }

        if (!_worker.supportsPreCompactHook) {
          if (reading.availability == ContextMeasurementAvailability.unavailable) {
            _reportContextCapture(sessionId, context, 'reserve', CompactionCaptureStatus.unavailable);
          } else if (_contextMonitor.withinReserve(reading)) {
            await _captureContext(sessionId, turnId, continuity, context, 'reserve', finalAnswerId: original.id);
          }
        }
      } catch (e, st) {
        final wasCancelled = _cancelledTurns.remove(turnId);
        _cancellingTurns.remove(turnId);
        final acceptedCancel =
            _acceptedCancelCleanupPending.contains(turnId) || _externallyCompletedTurns.contains(turnId);
        final loopDetection = _loopDetectedTurns.remove(turnId);
        if (wasCancelled) {
          TurnRunner._log.info('Turn $turnId cancelled');
        } else {
          TurnRunner._log.warning('Turn $turnId failed', e, st);
        }
        // A failed original/index transaction must not publish the same answer as a partial transcript.
        if (!acceptedCancel && !settlingOriginal) {
          try {
            var partial = e is _ProviderResumeRefused ? '' : buffer.toString();
            if (partial.isNotEmpty && _redactor != null) {
              partial = _redactor.redact(partial);
            }
            // Post loop detection message if this was a loop-cancelled turn.
            final loopMsg = loopDetection != null ? '[Loop detected: ${loopDetection.message}]' : null;
            await TurnCompletion.persistFailure(
              _messages,
              expectedLifetime: admittedLifetime,
              sessionId: sessionId,
              requestId: admittedRequestId,
              turnId: turnId,
              status: wasCancelled ? TurnStatus.cancelled : TurnStatus.failed,
              content:
                  loopMsg ?? (partial.isNotEmpty ? partial : (wasCancelled ? '[Turn cancelled]' : '[Turn failed]')),
            );
          } catch (e) {
            TurnRunner._log.warning('Failed to persist partial message after turn failure: $e');
          }
        }
        toolHooks.finalizePendingToolCalls();
        outcome = TurnOutcome(
          turnId: turnId,
          sessionId: sessionId,
          status: wasCancelled ? TurnStatus.cancelled : TurnStatus.failed,
          failedBeforeDispatch: !wasCancelled && !providerDispatched,
          errorMessage: wasCancelled ? null : _turnFailureMessage(e),
          responseRefused: providerCompleted && e is _ProviderResumeRefused && !wasCancelled,
          turnDuration: stopwatch.elapsed,
          toolCalls: List.unmodifiable(toolHooks.completedToolCalls),
          toolCallCount: toolHooks.toolCallCount,
          failedToolCallCount: toolHooks.failedToolCallCount,
          completedAt: DateTime.now(),
          loopDetection: loopDetection,
        );
        if (!acceptedCancel && audience?.canWritePrivateCorpus == true) {
          unawaited(
            _selfImprovement?.appendError(
              errorType: wasCancelled ? 'TURN_CANCELLED' : 'TURN_FAILURE',
              sessionId: sessionId,
              context: '$e',
            ),
          );
        }
      }
    } finally {
      _clearTurnPolicy(sessionId, turnId);
      statusTickTimer?.cancel();
      turnTimeoutTimer?.cancel();
      await eventSub.cancel();
      await pendingCapture;
      await _toolHistoryWrites;
      final activeStillThisTurn = _activeTurns[sessionId]?.turnId == turnId;
      final cancelCleanupPending = _acceptedCancelCleanupPending.contains(turnId);
      if (activeStillThisTurn) {
        _turnProgressSnapshots.remove(sessionId);
        _runtimeWaits.remove(sessionId)?.dispose();
      }
      final recentTaskId = activeStillThisTurn ? _activeTurns[sessionId]?.taskId : _recentTaskIds[turnId];
      final resolved =
          outcome ??
          TurnOutcome(
            turnId: turnId,
            sessionId: sessionId,
            status: TurnStatus.failed,
            errorMessage: 'Unexpected internal error',
            completedAt: DateTime.now(),
          );
      if (!cancelCleanupPending) {
        _rememberRecentOutcome(resolved, taskId: recentTaskId);
        _outcomePending.remove(turnId)?.complete(resolved);
      }
      if (activeStillThisTurn && !cancelCleanupPending) {
        switch (resolved.status) {
          case TurnStatus.completed:
            _emitWaitState(sessionId, TurnWaitState.completed);
          case TurnStatus.failed:
            _emitWaitState(sessionId, TurnWaitState.failed);
          case TurnStatus.cancelled:
            _emitWaitState(sessionId, TurnWaitState.cancelled);
        }
      }
      // Normal completion and cancellation inspect this set before finally; this
      // unconditional removal also covers throw and early-return paths.
      _externallyCompletedTurns.remove(turnId);
      _postProviderTurns.remove(turnId);
      _promptProvenance.remove(turnId);
      _turnToolHooks.remove(turnId);
      if (!cancelCleanupPending) _cancellingTurns.remove(turnId);
      if (activeStillThisTurn && !cancelCleanupPending) {
        _activeTurns.remove(sessionId);
        if (!_externallyAdmittedTurns.contains(turnId)) _lockManager.release(sessionId);
      }
      _governanceEnforcer.cleanupTurn(turnId);

      if (activeStillThisTurn && !cancelCleanupPending) _forgetReservation(turnPolicy!);
      _acceptedCancelCleanupPending.remove(turnId);
    }
  }

  Future<void> _publishToolApprovalRequest({
    required String sessionId,
    required String turnId,
    required ToolApprovalWaitEvent event,
  }) async {
    final observer = _toolApprovalRequested;
    final expiresAt = event.expiresAt;
    if (observer == null || expiresAt == null) {
      await resolveToolApproval(turnId: turnId, requestId: event.requestId, approved: false);
      return;
    }
    try {
      await observer(
        RuntimeToolApprovalRequest(
          sessionId: sessionId,
          turnId: turnId,
          requestId: event.requestId,
          action: event.toolName,
          target: event.input,
          expiresAt: expiresAt,
        ),
      );
    } catch (error, stackTrace) {
      TurnRunner._log.warning('Failed to retain runtime approval ${event.requestId}', error, stackTrace);
      await resolveToolApproval(turnId: turnId, requestId: event.requestId, approved: false);
    }
  }

  void _enqueueToolHistoryEvent(String sessionId, String turnId, BridgeEvent event) {
    _toolHistoryWrites = _toolHistoryWrites.then((_) async {
      try {
        await _toolHistoryObserved?.call(sessionId, turnId, event);
      } catch (error, stackTrace) {
        TurnRunner._log.warning('Failed to retain tool history for turn $turnId', error, stackTrace);
      }
    });
  }
}
