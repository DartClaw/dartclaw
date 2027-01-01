part of 'harness_wiring.dart';

extension on HarnessWiring {
  void _wireLogicalAgentSessions(String defaultProviderId, TurnManager? Function() turnManagerGetter) {
    _logicalAgentSessions = LogicalAgentSessionService(
      dispatch:
          ({
            required sessionId,
            required message,
            required agentId,
            required createSession,
            required provenance,
            required checkResponse,
          }) async {
            final definition =
                _logicalAgentSessions.agentDefinition(agentId) ?? (throw StateError('Unknown agent: $agentId'));
            final trimmedModel = definition.model?.trim();
            final trimmedEffort = definition.effort?.trim();
            final agentProviderId = logicalAgentProviderId(definition, defaultProviderId);
            final callerOrigin = mcpCallerOrigin(provenance);
            final RunOrigin origin;
            Session? session;
            if (createSession) {
              origin = callerOrigin;
              if (_workRefusal?.call(origin) case final refusal?) throw StateError(refusal);
              final policy = _policyResolver.resolveForAgent(definition);
              session = await _storage.sessions.getOrCreateByKey(
                sessionId,
                type: SessionType.logicalAgent,
                provider: agentProviderId,
                securityProfile: policy.containerProfile,
                executionMode: policy.mode,
                workspace: definition.workspace,
              );
            } else {
              session = await _storage.sessions.getByKey(sessionId);
              if (session == null || session.type != SessionType.logicalAgent) {
                throw StateError('Unknown logical-agent session: $sessionId');
              }
              origin = await _logicalAgentOrigin(session.id);
              if (callerOrigin.channelType != null &&
                  (callerOrigin.admittingRow != origin.admittingRow ||
                      callerOrigin.sessionKey != origin.sessionKey ||
                      callerOrigin.senderId != origin.senderId)) {
                throw StateError('This logical-agent session belongs to a different work origin.');
              }
            }
            if (_workRefusal?.call(origin) case final refusal?) throw StateError(refusal);
            final turnProvenance = originProvenance(origin);
            final replayScope = turnProvenance == null ? null : _currentChannelReplayScope?.call(turnProvenance);
            if (turnProvenance != null && replayScope == null) {
              throw StateError('Channel work requires a current replay grant on its original route.');
            }
            if (session.provider == null) {
              throw StateError('Logical-agent session is missing its pinned provider: $sessionId');
            }
            // A session pinned before execution mode existed carries only a
            // profile; the resolver derives its mode and TurnManager persists the
            // derived value forward. A missing mode is never itself a rejection.
            final sessionPolicy = _policyResolver.resolveForPinnedSession(
              sessionId: session.id,
              executionMode: session.executionMode,
              securityProfile: session.securityProfile,
            );
            AgentWorkspace.requireCurrent(
              sessionId: session.id,
              agentId: agentId,
              pinned: session.workspace,
              configured: definition.workspace,
            );

            final turns = turnManagerGetter() ?? (throw StateError(HarnessWiring._noServerSurface));
            final agentScope = sessionPolicy.containerProfile == SecurityProfile.restricted.id
                ? PromptScope.restricted
                : PromptScope.task;
            final agentBehavior = _agentMap.containsKey(agentId)
                ? agentWorkerBehavior(agentId, agentScope)
                : _snapshotBehavior(definition.prompt);
            final turnId = await turns.reserveTurn(
              session.id,
              agentName: agentId,
              model: trimmedModel == null || trimmedModel.isEmpty ? null : trimmedModel,
              effort: trimmedEffort == null || trimmedEffort.isEmpty ? null : trimmedEffort,
              behaviorOverride: agentBehavior,
              // TaskToolFilterGuard matches canonical names only; `tools:` may be spelled provider-natively.
              allowedTools: definition.allowedTools
                  .map(ToolPolicyCascade.normalizeEntry)
                  .toSet()
                  .toList(growable: false),
              workerPolicy: sessionPolicy,
              outputSchema: definition.outputSchema,
              outputSchemaWhenSupported: true,
              promptScope: agentScope,
              provenance: turnProvenance,
            );
            try {
              final active = await TurnCompletion.admit(
                _storage.messages,
                turnId: turnId,
                replayScope: replayScope,
                sessionId: session.id,
                content: message,
                metadata: createSession ? jsonEncode({'logicalAgentOrigin': origin.toJson()}) : null,
              );
              turns.executeTurn(
                session.id,
                turnId,
                [
                  {
                    'role': active.role,
                    'content': active.content,
                    admittedRequestIdKey: active.id,
                    channelReplayScopeKey: ?replayScope,
                  },
                ],
                source: createSession ? 'sessions_spawn' : 'sessions_send',
                agentName: agentId,
                checkResponse: checkResponse,
              );
            } catch (_) {
              turns.releaseTurn(session.id, turnId);
              rethrow;
            }
            final outcome = await turns.waitForOutcome(session.id, turnId);
            if (outcome.status != TurnStatus.completed) {
              if (outcome.responseRefused) return ToolResult.error(outcome.errorMessage!);
              throw StateError('Agent turn failed: ${outcome.errorMessage}');
            }
            return ToolResult.text(outcome.responseText ?? (throw StateError('No assistant response in session')));
          },
      discardSession: (sessionId) async {
        final session = await _storage.sessions.getByKey(sessionId);
        if (session == null) {
          await _storage.sessions.removeKeyMapping(sessionId);
          return;
        }
        try {
          final turns = turnManagerGetter() ?? (throw StateError(HarnessWiring._noServerSurface));
          await turns.resetProviderSessionContinuity(session.id);
        } finally {
          try {
            if (session.type == SessionType.logicalAgent) {
              await _storage.sessions.updateSessionType(session.id, SessionType.archive);
            }
          } finally {
            await _storage.sessions.removeKeyMapping(sessionId);
          }
        }
      },
      agents: _agentMap,
      contentGuard: _security.contentGuard,
      auditLogger: _security.auditLogger,
    );
  }

  Future<RunOrigin> _logicalAgentOrigin(String sessionId) async {
    final history = await _storage.messages.getMessages(sessionId);
    final metadata = history.where((message) => message.role == 'user').firstOrNull?.metadata;
    if (metadata == null) return RunOrigin.unknown;
    final decoded = jsonDecode(metadata);
    return RunOrigin.fromJson(decoded is Map ? decoded['logicalAgentOrigin'] : null);
  }
}
