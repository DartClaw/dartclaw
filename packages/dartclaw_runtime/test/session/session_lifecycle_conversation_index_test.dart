import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show ConversationIndexProjection, PostgresFtsTable;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/maintenance/session_maintenance_service.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_runtime/src/session/session_reset_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory dataDir;
  late DartclawConfig config;
  late StorageWiring storage;
  late SessionResetService reset;

  setUp(() async {
    dataDir = Directory.systemTemp.createTempSync('conversation_lifecycle_');
    config = DartclawConfig(server: ServerConfig(dataDir: dataDir.path));
    final indices = <PostgresFtsTable, InMemoryFullTextIndex>{};
    storage = StorageWiring(
      config: config,
      eventBus: EventBus(),
      taskBackendFactory: (_) async => openPreparedTaskBackend(),
      taskBackendIsPrepared: true,
      searchIndexFactory: (_, table, {required withinTransaction}) =>
          indices.putIfAbsent(table, InMemoryFullTextIndex.new),
      exitFn: (code) => throw StateError('unexpected exit $code'),
    );
    await storage.wire();
    reset = SessionResetService(sessions: storage.sessions, messages: storage.messages, resetHour: -1);
  });

  tearDown(() async {
    reset.dispose();
    await storage.messages.dispose();
    await storage.dispose();
    if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
  });

  test('keeps internal origin excluded after archive and rebuild', () async {
    final priorChat = await storage.sessions.getOrCreateByKey(
      SessionKey.groupShared(channelType: 'slack', groupId: 'legacy-group'),
      type: SessionType.channel,
    );
    final unknown = await storage.sessions.createSession(type: SessionType.archive);
    final legacyResumed = await storage.sessions.createSession(
      channelKey: SessionKey.logicalAgentSession(agentId: 'research', conversationId: 'legacy-resumed'),
    );
    final legacyResumedFile = File(p.join(config.sessionsDir, legacyResumed.id, 'meta.json'));
    final legacyResumedMetadata = jsonDecode(legacyResumedFile.readAsStringSync()) as Map<String, dynamic>;
    legacyResumedMetadata.remove('originType');
    legacyResumedFile.writeAsStringSync(jsonEncode(legacyResumedMetadata));
    final internal = [
      for (final type in [SessionType.logicalAgent, SessionType.cron, SessionType.task])
        await storage.sessions.createSession(type: type),
    ];
    final originals = <String, Message>{};
    for (final session in [priorChat, unknown, legacyResumed, ...internal]) {
      originals[session.id] = await storage.messages.insertMessage(
        sessionId: session.id,
        role: 'assistant',
        content: 'originneedle ${session.type.name}',
      );
    }
    await storage.sessions.updateSessionType(priorChat.id, SessionType.archive);
    for (final session in [priorChat, unknown, ...internal]) {
      final legacyFile = File(p.join(config.sessionsDir, session.id, 'meta.json'));
      final legacy = jsonDecode(legacyFile.readAsStringSync()) as Map<String, dynamic>;
      legacy.remove('originType');
      legacyFile.writeAsStringSync(jsonEncode(legacy));
      _ageSession(config.sessionsDir, session.id);
    }

    final maintenance = SessionMaintenanceService(
      sessions: storage.sessions,
      config: const SessionMaintenanceConfig(
        mode: MaintenanceMode.enforce,
        pruneAfterDays: 30,
        maxSessions: 0,
        cronRetentionHours: 0,
      ),
      activeChannelKeys: const {},
      activeJobIds: const {},
      sessionsDir: config.sessionsDir,
    );
    final report = await maintenance.run();
    expect(report.actions.map((action) => action.sessionId), unorderedEquals([internal[0].id, internal[1].id]));
    expect((await storage.sessions.getSession(internal.last.id))!.type, SessionType.task);
    await storage.sessions.updateSessionType(internal.last.id, SessionType.archive);

    final expected = {originals[priorChat.id]!.id};
    await _expectIds(storage, 'originneedle', expected);
    await ConversationIndexProjection(
      sessions: storage.sessions,
      messages: storage.messages,
    ).rebuild(storage.conversationIndex);
    await _expectIds(storage, 'originneedle', expected);
    for (final session in [unknown, legacyResumed, ...internal]) {
      expect((await storage.messages.getMessages(session.id)).single.id, originals[session.id]!.id);
    }
    await storage.sessions.updateSessionType(internal.first.id, SessionType.user);
    await _expectIds(storage, 'originneedle', expected);
  });

  test('unkeyed reset removes rows while archived conversations remain searchable', () async {
    final channelKey = SessionKey.dmShared();
    final channel = await storage.sessions.getOrCreateByKey(channelKey, type: SessionType.channel);
    final channelMessage = await storage.messages.insertMessage(
      sessionId: channel.id,
      role: 'assistant',
      content: 'lifecycleneedle channel retained',
    );
    final channelFile = File(p.join(config.sessionsDir, channel.id, 'messages.ndjson'));
    final channelBytes = channelFile.readAsBytesSync();
    final unkeyed = await storage.sessions.createSession();
    final cleared = await storage.messages.insertMessage(
      sessionId: unkeyed.id,
      role: 'user',
      content: 'lifecycleneedle clear removed',
    );
    final stale = await storage.sessions.createSession();
    final staleMessage = await storage.messages.insertMessage(
      sessionId: stale.id,
      role: 'assistant',
      content: 'lifecycleneedle maintenance retained',
    );
    final staleFile = File(p.join(config.sessionsDir, stale.id, 'messages.ndjson'));
    final staleBytes = staleFile.readAsBytesSync();
    await _expectIds(storage, 'lifecycleneedle', {channelMessage.id, cleared.id, staleMessage.id});

    await reset.resetSession(channel.id);

    await _expectIds(storage, 'lifecycleneedle', {channelMessage.id, cleared.id, staleMessage.id});
    expect(channelFile.readAsBytesSync(), channelBytes);
    final replacement = await storage.sessions.getByKey(channelKey);
    expect(replacement, isNotNull);
    expect(replacement!.id, isNot(channel.id));

    await reset.resetSession(unkeyed.id);

    await _expectIds(storage, 'lifecycleneedle', {channelMessage.id, staleMessage.id});
    expect(await storage.messages.getMessages(unkeyed.id), isEmpty);

    _ageSession(config.sessionsDir, stale.id);
    final maintenance = SessionMaintenanceService(
      sessions: storage.sessions,
      config: const SessionMaintenanceConfig(
        mode: MaintenanceMode.enforce,
        pruneAfterDays: 30,
        maxSessions: 0,
        maxDiskMb: 0,
        cronRetentionHours: 0,
      ),
      activeChannelKeys: const {},
      activeJobIds: const {},
      sessionsDir: config.sessionsDir,
    );

    final report = await maintenance.run();

    expect(report.sessionsArchived, 1);
    await _expectIds(storage, 'lifecycleneedle', {channelMessage.id, staleMessage.id});
    expect(staleFile.readAsBytesSync(), staleBytes);

    await storage.sessions.updateSessionType(stale.id, SessionType.user);

    await _expectIds(storage, 'lifecycleneedle', {channelMessage.id, staleMessage.id});
  });
}

void _ageSession(String sessionsDir, String sessionId) {
  final file = File(p.join(sessionsDir, sessionId, 'meta.json'));
  final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  json['updatedAt'] = DateTime.utc(2025).toIso8601String();
  file.writeAsStringSync(jsonEncode(json));
}

Future<void> _expectIds(StorageWiring storage, String query, Set<String> expected) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    final actual = (await storage.conversationSearch.search(query)).map((hit) => hit.messageId).toSet();
    if (actual.length == expected.length && actual.containsAll(expected)) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  final actual = (await storage.conversationSearch.search(query)).map((hit) => hit.messageId).toSet();
  expect(actual, expected);
}
