import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late DartclawConfig config;
  setUp(() async {
    root = Directory.systemTemp.createTempSync('hybrid_lifecycle_');
    config = DartclawConfig(
      server: ServerConfig(dataDir: root.path),
      search: const SearchConfig(backend: 'hybrid'),
    );
    await seedCanonicalMemory(
      config.workspaceDir,
      topics: const {
        'preferences': ['memoryneedle prefers tea'],
      },
    );
  });
  tearDown(() => root.deleteSync(recursive: true));

  for (final healthChange in ['none', 'degraded', 'missing', 'malformed', 'new revision']) {
    test('inspection releases results and diagnostics only for unchanged current health: $healthChange', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      var queryCalls = 0;
      final diagnostics = <SearchDiagnostics>[];
      final backend = PostgresVectorTestBackend();
      final indices = <PostgresFtsTable, InMemoryFullTextIndex>{};
      final wiring = StorageWiring(
        config: config,
        eventBus: EventBus(),
        exitFn: (code) => throw StateError('Unexpected exit $code'),
        taskBackendFactory: (_) async => backend,
        taskBackendIsPrepared: true,
        searchIndexFactory: (_, table, {required withinTransaction}) =>
            indices.putIfAbsent(table, InMemoryFullTextIndex.new),
        embeddingProviderFactory: () => CallbackEmbeddingProvider(
          embedQuery: (_) async {
            queryCalls++;
            entered.complete();
            await release.future;
            return [1, 0];
          },
        ),
      );
      await wiring.wire();
      try {
        final query = wiring.inspectMemorySearch('memoryneedle', diagnostics: diagnostics.add);
        await entered.future;
        expect(diagnostics, isEmpty, reason: 'Diagnostics must remain buffered until the after-probe');
        final manifest = await wiring.memoryCorpus.manifest();
        switch (healthChange) {
          case 'degraded':
            await wiring.indexHealth.recordDegraded(
              canonicalRevision: manifest.collectionRevision,
              canonicalFingerprint: manifest.fingerprint,
              stage: 'test',
              reason: 'Injected degraded evidence',
            );
          case 'missing':
            File(wiring.indexHealth.path).deleteSync();
          case 'malformed':
            File(wiring.indexHealth.path).writeAsStringSync('malformed');
          case 'new revision':
            await wiring.memoryFile.appendDailyLog(
              'A canonical update during inspection',
              source: MemorySourceRef(
                originKind: MemoryOriginKind.dailyLog,
                sourceLocator: 'test/A canonical update during inspection',
                sourceEvent: 'turn:fixture',
                audiencePrincipal: 'owner',
              ),
            );
          case 'none':
            break;
        }
        release.complete();
        final result = await query;
        if (healthChange == 'none') {
          expect(result!.single.chunk, contains('memoryneedle'));
          expect(diagnostics, hasLength(1));
          expect(diagnostics.single.candidates, isNotEmpty);
        } else {
          expect(result, isNull);
          expect(diagnostics, isEmpty);
        }
        expect(queryCalls, 1);
      } finally {
        if (!release.isCompleted) release.complete();
        await wiring.dispose();
      }
    });
  }

  test('stale health before inspection prevents the query and all diagnostics', () async {
    final backend = PostgresVectorTestBackend();
    final indices = <PostgresFtsTable, InMemoryFullTextIndex>{};
    final wiring = StorageWiring(
      config: config,
      eventBus: EventBus(),
      exitFn: (code) => throw StateError('Unexpected exit $code'),
      taskBackendFactory: (_) async => backend,
      taskBackendIsPrepared: true,
      searchIndexFactory: (_, table, {required withinTransaction}) =>
          indices.putIfAbsent(table, InMemoryFullTextIndex.new),
      embeddingProviderFactory: () =>
          CallbackEmbeddingProvider(embedQuery: (_) => throw StateError('A stale index must not be queried')),
    );
    await wiring.wire();
    try {
      final manifest = await wiring.memoryCorpus.manifest();
      await wiring.indexHealth.recordDegraded(
        canonicalRevision: manifest.collectionRevision,
        canonicalFingerprint: manifest.fingerprint,
        stage: 'test',
        reason: 'Stale before query',
      );
      final diagnostics = <SearchDiagnostics>[];
      expect(await wiring.inspectMemorySearch('memoryneedle', diagnostics: diagnostics.add), isNull);
      expect(diagnostics, isEmpty);
      expect((await wiring.searchBackend.search('memoryneedle')).results, isEmpty);
    } finally {
      await wiring.dispose();
    }
  });

  for (final disposeFails in [false, true]) {
    test('shutdown drains both mutations before provider and stores close, disposal failure=$disposeFails', () async {
      final memoryStarted = Completer<void>();
      final conversationStarted = Completer<void>();
      final release = Completer<void>();
      var holdEmbeddings = false;
      var providerDisposals = 0;
      final backend = _LifecyclePostgresBackend();
      List<VectorRecord>? retainedConversations;
      List<VectorRecord>? retainedMemory;
      final indices = <PostgresFtsTable, InMemoryFullTextIndex>{};
      final wiring = StorageWiring(
        config: config,
        eventBus: EventBus(),
        exitFn: (code) => throw StateError('Unexpected exit $code'),
        taskBackendFactory: (_) async => backend,
        taskBackendIsPrepared: true,
        searchIndexFactory: (_, table, {required withinTransaction}) =>
            indices.putIfAbsent(table, InMemoryFullTextIndex.new),
        embeddingProviderFactory: () => CallbackEmbeddingProvider(
          embedDocuments: (documents) async {
            if (holdEmbeddings && documents.any((text) => text.contains('pendingmemory'))) {
              memoryStarted.complete();
              await release.future;
            }
            if (holdEmbeddings && documents.any((text) => text.contains('pendingconversation'))) {
              conversationStarted.complete();
              await release.future;
            }
            return [
              for (final _ in documents) [1, 0],
            ];
          },
          dispose: () async {
            providerDisposals++;
            expect(release.isCompleted, isTrue, reason: 'The shared provider must outlive both pending mutations');
            expect(await backend.query('SELECT 1 AS alive'), [
              {'alive': 1},
            ]);
            retainedConversations = await PostgresVectorIndex(
              backend,
              table: VectorTable.conversationChunks,
            ).list(userId: 'owner');
            retainedMemory = await PostgresVectorIndex(backend, table: VectorTable.memoryChunks).list(userId: 'owner');
            expect(retainedConversations, hasLength(1));
            if (disposeFails) throw StateError('Injected provider disposal failure');
          },
        ),
      );
      await wiring.wire();
      holdEmbeddings = true;
      final memoryWrite = wiring.memoryFile.appendDailyLog(
        'pendingmemory',
        source: MemorySourceRef(
          originKind: MemoryOriginKind.dailyLog,
          sourceLocator: 'test/pendingmemory',
          sourceEvent: 'turn:fixture',
          audiencePrincipal: 'owner',
        ),
      );
      final session = await wiring.sessions.createSession();
      final message = await wiring.messages.insertMessage(
        sessionId: session.id,
        role: 'user',
        content: 'pendingconversation',
      );
      await Future.wait([memoryStarted.future, conversationStarted.future]);
      final closing = wiring.dispose();
      final closeExpectation = disposeFails ? expectLater(closing, throwsStateError) : expectLater(closing, completes);
      await pumpEventQueue();
      expect(providerDisposals, 0);
      expect(await backend.query('SELECT 1 AS alive'), [
        {'alive': 1},
      ]);
      release.complete();
      await memoryWrite;
      await closeExpectation;
      expect(providerDisposals, 1);
      await expectLater(() => backend.query('SELECT 1'), throwsStateError);
      expect(
        retainedConversations!.single.documentId,
        ConversationIndexProjection.documentId(session.id, message.id, lifetime: 0),
      );
      expect(retainedMemory, hasLength(2));
    });
  }
}

final class _LifecyclePostgresBackend implements DatabaseBackend {
  final PostgresVectorTestBackend _vectors = PostgresVectorTestBackend();
  var _closed = false;

  @override
  Future<void> close() async {
    _closed = true;
    await _vectors.close();
  }

  @override
  Future<int> execute(String sql, [List<Object?> parameters = const []]) {
    _ensureOpen();
    return _vectors.execute(sql, parameters);
  }

  @override
  Future<DatabaseStatement> prepare(String sql) {
    _ensureOpen();
    return _vectors.prepare(sql);
  }

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> parameters = const []]) {
    _ensureOpen();
    if (sql.trimLeft().startsWith('SELECT 1')) {
      return Future.value(const [
        <String, Object?>{'alive': 1},
      ]);
    }
    return _vectors.query(sql, parameters);
  }

  @override
  Future<T> transaction<T>(Future<T> Function(DatabaseBackend tx) body) {
    _ensureOpen();
    return _vectors.transaction((_) => body(this));
  }

  void _ensureOpen() {
    if (_closed) throw StateError('Database backend is closed');
  }
}
