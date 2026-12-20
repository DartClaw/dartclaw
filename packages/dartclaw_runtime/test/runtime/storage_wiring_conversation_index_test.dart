import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:dartclaw_workflow/testing.dart';
import 'package:test/test.dart';

void main() {
  late Directory dataDir;
  late DartclawConfig config;

  setUp(() {
    dataDir = Directory.systemTemp.createTempSync('conversation_wiring_');
    config = DartclawConfig(server: ServerConfig(dataDir: dataDir.path));
  });

  tearDown(() {
    if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
  });

  test('DartclawRuntime.build reconstructs persisted conversation messages', () async {
    const sessionId = '11111111-1111-4111-8111-111111111111';
    const messageId = '22222222-2222-4222-8222-222222222222';
    const timestamp = '2026-01-01T00:00:00.000Z';
    final sessionDir = Directory('${config.sessionsDir}/$sessionId')..createSync(recursive: true);
    File(
      '${sessionDir.path}/meta.json',
    ).writeAsStringSync(jsonEncode({'id': sessionId, 'type': 'user', 'createdAt': timestamp, 'updatedAt': timestamp}));
    File('${sessionDir.path}/messages.ndjson').writeAsStringSync(
      '${jsonEncode({'id': messageId, 'sessionId': sessionId, 'role': 'assistant', 'content': 'runtimecomposition conversation evidence', 'createdAt': timestamp})}\n',
    );
    final configFile = File('${dataDir.path}/dartclaw.yaml')..writeAsStringSync('# fixture\n');
    final runtimeConfig = DartclawConfig(
      agent: const AgentConfig(provider: 'claude'),
      credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
      ),
      gateway: const GatewayConfig(authMode: 'none'),
      server: ServerConfig(dataDir: dataDir.path, claudeExecutable: Platform.resolvedExecutable),
    );
    final indices = <PostgresFtsTable, InMemoryFullTextIndex>{};
    final runtime = await DartclawRuntime.build(
      runtimeConfig,
      dataDir: dataDir.path,
      port: 0,
      harnessFactory: HarnessFactory()..register('claude', (_) => FakeAgentHarness()),
      taskBackendFactory: (_) async => openPreparedTaskBackend(),
      taskBackendIsPrepared: true,
      searchIndexFactory: (_, table, {required withinTransaction}) =>
          indices.putIfAbsent(table, InMemoryFullTextIndex.new),
      taskRepositoryFactory: (_) => InMemoryTaskRepository(),
      workflowRunRepositoryFactory: (_) => InMemoryWorkflowRunRepository(),
      agentExecutionRepositoryFactory: (_) => InMemoryAgentExecutionRepository(),
      workflowStepExecutionRepositoryFactory: (_) => InMemoryWorkflowStepExecutionRepository(),
      executionRepositoryTransactorFactory: (_) => const InMemoryExecutionRepositoryTransactor(),
      stderrLine: (_) {},
      exitFn: (code) => throw StateError('unexpected exit $code'),
      resolvedConfigPath: configFile.path,
      messageRedactor: MessageRedactor(),
      resolvedAssets: const ResolvedAssets.embedded(),
      runWorkflowSkillsBootstrap: false,
      providerAuthPreflight: FakeProviderAuthPreflight(),
    );
    await runtime.shutdown();
    final hits = await indices[PostgresFtsTable.conversationChunks]!.search('runtimecomposition', userId: 'owner');
    expect(hits.map((hit) => hit.id), [ConversationIndexProjection.documentId(sessionId, messageId)]);
    expect(hits.single.metadata, {
      'session_id': ConversationIndexProjection.scopeId(sessionId, 0),
      'role': 'assistant',
    });
  });

  test('a memory rebuild reprojects conversation rows from authoritative NDJSON', () async {
    final indices = <PostgresFtsTable, InMemoryFullTextIndex>{};
    final first = await _wire(config, indices: indices);
    final session = await first.sessions.createSession();
    final message = await first.messages.insertMessage(
      sessionId: session.id,
      role: 'assistant',
      content: 'reprojected conversation evidence',
    );
    await _waitForHit(first, 'reprojected');
    await _close(first);

    File(IndexHealthStore(workspaceDir: config.workspaceDir).path).deleteSync();
    final second = await _wire(config, indices: indices);
    try {
      final hits = await second.conversationSearch.search('reprojected');
      expect(hits.map((hit) => hit.messageId), [message.id]);
      expect(hits.single.sessionId, session.id);
    } finally {
      await _close(second);
    }
  });

  test('administrative search retains a removed workspace principal without exposing it through owner scope', () async {
    final sessions = SessionService(baseDir: config.sessionsDir);
    final messages = MessageService(baseDir: config.sessionsDir);
    final removed = await sessions.createSession(
      workspace: AgentWorkspace.pinned(agentId: 'removed', directory: '${dataDir.path}/removed-workspace'),
    );
    final message = await messages.insertMessage(
      sessionId: removed.id,
      role: 'assistant',
      content: 'removedworkspace conversation evidence',
    );
    await messages.dispose();

    final wiring = await _wire(config);
    try {
      expect(
        (await wiring.conversationSearch.searchAdministrative('removedworkspace')).hits.map((hit) => hit.messageId),
        [message.id],
      );
      expect(await wiring.conversationIndex.search('removedworkspace', userId: 'owner'), isEmpty);
      expect(
        (await wiring.conversationIndex.search('removedworkspace', userId: 'agent:removed')).single.id,
        ConversationIndexProjection.documentId(removed.id, message.id),
      );
    } finally {
      await _close(wiring);
    }
  });

  test('the memory fast path retires old scopes and keeps current rows', () async {
    final indices = <PostgresFtsTable, InMemoryFullTextIndex>{};
    final first = await _wire(config, indices: indices);
    final session = await first.sessions.createSession();
    final message = await first.messages.insertMessage(
      sessionId: session.id,
      role: 'assistant',
      content: 'fastpathsentinel real original',
    );
    final index = first.conversationIndex;
    await first.conversationSearch.search('fastpathsentinel');
    await index.upsert([
      SearchDocument(
        id: 'legacy-conversation-row',
        chunks: const ['legacyneedle'],
        metadata: {'session_id': session.id, 'role': 'assistant'},
        timestamp: DateTime.utc(2026, 9, 9),
      ),
    ], userId: 'owner');
    await _close(first);

    final second = await _wire(config, indices: indices);
    try {
      expect((await second.conversationSearch.search('fastpathsentinel')).single.messageId, message.id);
      expect(await second.conversationIndex.search('legacyneedle', userId: 'owner'), isEmpty);
    } finally {
      await _close(second);
    }
  });

  test('the conversation projection indexes appended messages independently from memory rows', () async {
    final wiring = await _wire(config);
    try {
      final session = await wiring.sessions.createSession();
      final message = await wiring.messages.insertMessage(
        sessionId: session.id,
        role: 'user',
        content: 'fallback conversation evidence',
      );

      final hits = await _waitForHit(wiring, 'fallback');
      expect(hits.single.messageId, message.id);
      expect(wiring.conversationIndex, isNot(same(wiring.memoryIndex)));
    } finally {
      await _close(wiring);
    }
  });
}

Future<StorageWiring> _wire(DartclawConfig config, {Map<PostgresFtsTable, InMemoryFullTextIndex>? indices}) async {
  final resolvedIndices = indices ?? <PostgresFtsTable, InMemoryFullTextIndex>{};
  final wiring = StorageWiring(
    config: config,
    eventBus: EventBus(),
    taskBackendFactory: (_) async => openPreparedTaskBackend(),
    taskBackendIsPrepared: true,
    searchIndexFactory: (_, table, {required withinTransaction}) =>
        resolvedIndices.putIfAbsent(table, InMemoryFullTextIndex.new),
    exitFn: (code) => throw StateError('unexpected exit $code'),
  );
  await wiring.wire();
  return wiring;
}

Future<List<ConversationHit>> _waitForHit(StorageWiring wiring, String query) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    final hits = await wiring.conversationSearch.search(query);
    if (hits.isNotEmpty) return hits;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('Conversation index did not expose "$query" before the deadline');
}

Future<void> _close(StorageWiring wiring) async {
  await wiring.messages.dispose();
  await wiring.dispose();
}
