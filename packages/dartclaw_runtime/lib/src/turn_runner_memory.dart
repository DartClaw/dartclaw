part of 'turn_runner.dart';

const _dailyLogSessionTypes = {SessionType.main, SessionType.user, SessionType.channel};
const _dailyLogToolsTruncated = '[truncated: tool events]';

extension _TurnRunnerMemory on TurnRunner {
  Future<void> _appendDailyLog({
    required String sessionId,
    required String? source,
    required ConversationMemoryAudience audience,
    required String turnId,
    required String? userMessage,
    required String? admittedRequestId,
    required List<ToolUseEvent> toolEvents,
    required int toolEventCount,
    required String result,
  }) async {
    if (!audience.canWritePrivateCorpus || toolEventCount == 0 || toolEvents.isEmpty) return;
    final agentName = _activeTurns[sessionId]?.agentName;

    final now = DateTime.now();

    var title = 'Chat';
    final sessions = _sessions;
    if (sessions == null) return;
    try {
      final session = await sessions.getSession(sessionId);
      if (session == null || !_dailyLogSessionTypes.contains(session.type)) return;
      if (!(_dailyLogEligible?.call(session) ?? ConversationMemoryAudience.canRetainSource(session))) return;
      final resolver = _memoryFileForSession;
      final memFile = resolver != null
          ? resolver(session, agentName)
          : (agentName == null || agentName == 'main' ? _memoryFile : null);
      if (memFile == null) return;
      final t = session.title;
      if (t != null && t.isNotEmpty) title = t;

      await _appendDailyLogRecord(
        memFile: memFile,
        sessionId: sessionId,
        source: source,
        userMessage: userMessage,
        admittedRequestId: admittedRequestId,
        captureSource: admittedRequestId == null
            ? null
            : MemorySourceRef(
                originKind: MemoryOriginKind.dailyLog,
                sourceLocator: 'session:$sessionId/request:$admittedRequestId',
                sourceEvent: 'turn:$turnId',
                sessionRef: sessionId,
                audiencePrincipal: session.workspace?.storagePrincipal ?? 'owner',
              ),
        toolEvents: toolEvents,
        toolEventCount: toolEventCount,
        result: result,
        title: title,
        now: now,
      );
    } catch (e) {
      TurnRunner._log.fine('Failed to fetch session title for daily log: $e');
    }
  }

  Future<void> _appendDailyLogRecord({
    required MemoryFileService memFile,
    required String sessionId,
    required String? source,
    required String? userMessage,
    required String? admittedRequestId,
    required MemorySourceRef? captureSource,
    required List<ToolUseEvent> toolEvents,
    required int toolEventCount,
    required String result,
    required String title,
    required DateTime now,
  }) async {
    var loggedUserMessage = userMessage;
    if (source == 'web') {
      final original = admittedRequestId == null ? null : await _messages.getMessage(sessionId, admittedRequestId);
      if (original == null || original.role != 'user') {
        TurnRunner._log.fine('Skipping daily log because the admitted web original is unavailable');
        return;
      }
      loggedUserMessage = original.content;
    }

    final redactor = _redactor ?? MessageRedactor();
    final seen = <String>{};
    final toolSummaries = <String>[];
    var serializedToolBytes = 2;
    var bytesTruncated = false;
    final maxEvents = TurnToolHookCallbackHandler.maxRetainedToolEvents;
    final eventCount = toolEvents.length < maxEvents ? toolEvents.length : maxEvents;
    for (var i = 0; i < eventCount; i++) {
      final t = toolEvents[i];
      final serialized = DailyLogToolSerializer(redactor).serializeInput(t.input);
      final toolName = dailyLogText(redactor, t.toolName, 1024);
      final key = '$toolName:${serialized.identity}';
      if (seen.add(key)) {
        final summary = '$toolName(${serialized.summary})';
        final encodedBytes = utf8.encode(jsonEncode(summary)).length;
        final separatorBytes = toolSummaries.isEmpty ? 0 : 1;
        final markerBytes = utf8.encode(jsonEncode(dailyLogBytesTruncated)).length + 1;
        if (serializedToolBytes + separatorBytes + encodedBytes + markerBytes > dailyLogMaxSerializedToolBytes) {
          toolSummaries.add(dailyLogBytesTruncated);
          bytesTruncated = true;
          break;
        }
        toolSummaries.add(summary);
        serializedToolBytes += separatorBytes + encodedBytes;
      }
    }
    if (!bytesTruncated && toolEventCount > maxEvents) {
      final separatorBytes = toolSummaries.isEmpty ? 0 : 1;
      final markerBytes = utf8.encode(jsonEncode(_dailyLogToolsTruncated)).length;
      if (serializedToolBytes + separatorBytes + markerBytes <= dailyLogMaxSerializedToolBytes) {
        toolSummaries.add(_dailyLogToolsTruncated);
      } else {
        toolSummaries.add(dailyLogBytesTruncated);
      }
    }

    await memFile.appendDailyLog(
      buildDailyLogRecord(
        at: now,
        redactor: redactor,
        title: title,
        userMessage: loggedUserMessage ?? '(no message)',
        toolSummaries: toolSummaries,
        result: result,
      ),
      source: captureSource,
    );
  }
}
