part of 'turn_runner.dart';

typedef _LiveProviderContext = ({
  String scope,
  String prefix,
  int? replayRevision,
  bool complete,
  _ProviderContextState observation,
});

final class _ProviderResumeRefused implements Exception {
  const new(this.message);
  final String message;
}

final class _ProviderAdmission(
  final Session session,
  final int lifetime,
  final String scope,
  final String? policyScope,
  final Message request,
  final List<AdmittedExchange> exchanges,
  final List<Map<String, dynamic>> history,
  final bool originalsComplete,
  final int headCount,
  final int replayRevision,
  final bool? previousComplete,
  final _ProviderContextState? previousObservation,
);

String _continuityHash(Object? value) => sha256.convert(utf8.encode(jsonEncode(value))).toString();

List<String?> _exchangeFingerprint(Message request, Message answer) => [
  request.id,
  request.content,
  request.metadata,
  answer.id,
  answer.content,
  answer.metadata,
];

String _exchangeDigest(Iterable<AdmittedExchange> exchanges) =>
    _continuityHash([for (final exchange in exchanges) _exchangeFingerprint(exchange.request, exchange.answer)]);

List<String>? _normalizedGrants(List<String>? tools) => tools == null ? null : (tools.toSet().toList()..sort());

extension _TurnRunnerContinuity on TurnRunner {
  void _requireCurrentChannelReplayGrant(TurnProvenance? provenance, String? admittedGrant, String sessionId) {
    if (admittedGrant != null &&
        _currentChannelReplayScope != null &&
        channelReplayGrantFor(provenance) != admittedGrant) {
      TurnRunner._log.info('Provider input: session=$sessionId, path=refused, reason=channel grant changed');
      throw const _ProviderResumeRefused('The admitted channel grant changed before provider dispatch');
    }
  }

  String? _currentProviderPolicyScope(String? agentName) {
    final resolve = _providerPolicyScope;
    return resolve == null ? null : _continuityHash(resolve(TurnRunner._harnessAgentId(agentName)));
  }

  bool _hasCurrentReplayRevision(_ProviderAdmission admission) =>
      _messages.replayRevision(admission.session.id).revision == admission.replayRevision;

  void _requireCurrentProviderAdmission(_ProviderAdmission? admission, TurnContext? turn, String sessionId) {
    if (admission == null) return;
    if (admission.policyScope != _currentProviderPolicyScope(turn?.agentName)) {
      TurnRunner._log.info('Provider input: session=$sessionId, path=refused, reason=provider policy changed');
      throw const _ProviderResumeRefused('The admitted provider policy changed before provider dispatch');
    }
    if (!_hasCurrentReplayRevision(admission)) {
      TurnRunner._log.info('Provider input: session=$sessionId, path=refused, reason=transcript changed');
      throw const _ProviderResumeRefused('The admitted transcript changed before provider dispatch');
    }
  }

  Future<_ProviderAdmission?> _prepareProviderInput({
    required Session? session,
    required String sessionId,
    required TurnContext? turn,
    required String? requestId,
    required ConversationMemoryAudience audience,
    required String? channelScope,
    required String systemPrompt,
    required String? workflowGrant,
  }) async {
    final requested = turn?.providerSessionId;
    final live = _liveContexts.remove(sessionId);
    final state = session == null ? null : await _sessions?.getDispatchState(sessionId);
    final proof = session?.retention.isDurable == true && state != null
        ? await _sessions?.takeProviderContext(sessionId, state.lifetime)
        : null;

    _requireCurrentChannelReplayGrant(turn?.provenance, channelScope, sessionId);

    if (session == null ||
        state == null ||
        session.type == SessionType.archive ||
        state.clearing ||
        requestId == null ||
        (audience == ConversationMemoryAudience.channel && channelScope == null)) {
      if (requested != null) throw const _ProviderResumeRefused('Provider session resume requires verified coverage');
      await _worker.resetSessionContinuity(sessionId);
      return null;
    }
    final replayRevision = _messages.replayRevision(sessionId).revision;
    final window = workflowGrant != null
        ? (head: await _messages.getMessages(sessionId), tail: const <Message>[], complete: true)
        : await _messages.getRecoveryOriginals(sessionId);
    // Live claims exclude unsent requests. A removed queue item cannot form
    // an admitted exchange because it never acquired a turn or a completion.
    final originals = [...window.head, ...window.tail].where((item) => state.includesMessage(item.id)).toList();
    final request = originals.where((item) => item.id == requestId && item.role == 'user').firstOrNull;
    if (request == null) {
      if (requested != null) {
        throw const _ProviderResumeRefused('Provider session resume requires the admitted original');
      }
      await _worker.resetSessionContinuity(sessionId);
      return null;
    }
    final exchanges = selectAdmittedExchanges(originals, activeRequestId: requestId)
        .where(
          (pair) =>
              pair.completion.channelReplayScope == channelScope && pair.completion.workflowGrant == workflowGrant,
        )
        .toList();
    final history = _replayEntries(exchanges, channel: channelScope != null && workflowGrant == null);
    final headIds = window.complete ? null : {for (final original in window.head) original.id};
    final headCount = headIds == null
        ? exchanges.length
        : exchanges.takeWhile((pair) => headIds.contains(pair.answer.id) && headIds.contains(pair.request.id)).length;
    final policyScope = _currentProviderPolicyScope(turn?.agentName);
    final scope = _continuityHash([
      sessionId,
      state.lifetime,
      providerId,
      turn?.agentName,
      session.workspace?.agentId,
      session.workspace?.directory,
      (turn?.behaviorOverride ?? _behavior).workspaceDir,
      turn?.directory,
      executionPolicy.toJson(),
      turn?.model,
      turn?.effort,
      systemPrompt,
      audience.name,
      channelScope,
      workflowGrant ?? [_normalizedGrants(turn?.allowedTools), turn?.readOnly],
      policyScope,
    ]);
    final prefixHash = _exchangeDigest(exchanges);
    final harness = _worker;
    final compatibleLive =
        (harness is! ContextReadingSource || (harness as ContextReadingSource).retainsContext(sessionId)) &&
            live != null &&
            live.scope == scope &&
            (window.complete
                ? live.prefix == prefixHash
                : live.replayRevision != null && live.replayRevision == replayRevision)
        ? live
        : null;
    if (requested != null && (!window.complete || proof != _durableProof(requested, scope, prefixHash))) {
      TurnRunner._log.info('Provider input: session=$sessionId, path=refused, reason=unverified native coverage');
      throw const _ProviderResumeRefused('Provider session resume does not cover the current admitted context');
    }
    if (compatibleLive == null) await _worker.resetSessionContinuity(sessionId);
    return _ProviderAdmission(
      session,
      state.lifetime,
      scope,
      policyScope,
      request,
      exchanges,
      history,
      window.complete,
      headCount,
      replayRevision,
      requested == null ? compatibleLive?.complete : true,
      compatibleLive?.observation,
    );
  }

  List<Map<String, dynamic>> _replayEntries(Iterable<AdmittedExchange> exchanges, {required bool channel}) => [
    for (final exchange in exchanges) ...[
      _frameProviderSpeaker(admittedUserEntry(exchange.request, channel: channel)),
      {'role': 'assistant', 'content': exchange.answer.content, admittedCompletionKey: true},
    ],
  ];

  Map<String, dynamic> _frameProviderSpeaker(Map<String, dynamic> message) => {
    for (final entry in message.entries)
      if (entry.key != channelReplayScopeKey &&
          entry.key != workflowContinuityGrantKey &&
          entry.key != channelSpeakerKey)
        entry.key: entry.value,
    if (message[channelSpeakerKey] case final ChannelSpeaker speaker)
      'content': speaker.frame(message['content'] as String),
  };

  Future<String?> _settleProviderInput(
    _ProviderAdmission? admitted,
    Message answer,
    ProviderTurnInput? input,
    String? handle,
    _ProviderContextState observation,
  ) async {
    final sessionId = answer.sessionId;
    final path = input?.name ?? (_worker.supportsSessionContinuity ? 'untracked' : 'fresh');
    TurnRunner._log.info('Provider input: session=$sessionId, path=$path');
    if (admitted == null || input == null) return null;
    final complete =
        admitted.originalsComplete &&
        switch (input) {
          ProviderTurnInput.fresh || ProviderTurnInput.resumed => true,
          ProviderTurnInput.partial => false,
          ProviderTurnInput.live => admitted.previousComplete ?? false,
        };
    final nextPrefix = _continuityHash([
      for (final pair in admitted.exchanges) _exchangeFingerprint(pair.request, pair.answer),
      _exchangeFingerprint(admitted.request, answer),
    ]);
    if (_worker.supportsSessionContinuity) {
      final settled = _messages.replayRevision(sessionId);
      // The sampled tail may move. Only our own settlement can extend the
      // transcript revision witnessed when this turn was admitted.
      final stableRevision = settled.answerId == answer.id && settled.previous == admitted.replayRevision
          ? settled.revision
          : null;
      _liveContexts[sessionId] = (
        scope: admitted.scope,
        prefix: nextPrefix,
        replayRevision: stableRevision,
        complete: complete,
        observation: observation,
      );
    }
    if (handle == null || !complete || !admitted.session.retention.isDurable) return null;
    try {
      final saved = await _sessions?.recordProviderContext(
        sessionId,
        admitted.lifetime,
        _durableProof(handle, admitted.scope, nextPrefix),
      );
      return saved == true ? handle : null;
    } catch (error) {
      TurnRunner._log.warning('Provider session coverage could not be saved for session $sessionId', error);
      return null;
    }
  }

  String _durableProof(String handle, String scope, String prefix) => _continuityHash([handle, scope, prefix]);
}
