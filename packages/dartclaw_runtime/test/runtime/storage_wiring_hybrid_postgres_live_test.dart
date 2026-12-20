@Tags(['integration'])
library;

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show WorkspaceService;
import 'package:dartclaw_runtime/src/api/search_inspection_routes.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart' show McpCallerContext;
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';
import '../api/api_test_helpers.dart';

void main() {
  test('ranks semantic-only originals within the admitted PostgreSQL lifetime', () async {
    await withPostgresBackend((backend, _) async {
      final root = Directory.systemTemp.createTempSync('scoped_postgres_conversation_');
      addTearDown(() => root.deleteSync(recursive: true));
      final config = DartclawConfig(
        server: ServerConfig(dataDir: root.path),
        search: const SearchConfig(backend: 'hybrid'),
      );
      await seedCanonicalMemory(config.workspaceDir);
      final sessions = SessionService(baseDir: config.sessionsDir);
      final messages = MessageService(baseDir: config.sessionsDir);
      final eligible = await sessions.createSession();
      final excluded = await sessions.createSession();
      final original = await messages.insertMessage(
        sessionId: eligible.id,
        role: 'user',
        content: 'Thursday is approved',
      );
      for (var index = 0; index < 30; index++) {
        await messages.insertMessage(sessionId: excluded.id, role: 'user', content: 'excluded decision $index');
      }
      await messages.dispose();

      final wiring = StorageWiring(
        config: config,
        eventBus: EventBus(),
        taskBackendFactory: (_) async => backend,
        embeddingProviderFactory: () => CallbackEmbeddingProvider(
          embedQuery: (_) async => [1, 0],
          embedDocuments: (texts) async => [
            for (final text in texts)
              if (text.startsWith('excluded')) [1, 0] else [0.8, 0.6],
          ],
        ),
        exitFn: (code) => throw StateError('Unexpected exit $code'),
      );
      try {
        await wiring.wire();
        const query = 'launchdate';
        expect(await wiring.conversationIndex.search(query, userId: 'owner'), isEmpty);
        final observed = <SearchDiagnostics>[];
        final result = await wiring.conversationSearch.searchAdministrative(
          query,
          conversationLifetimes: {eligible.id: 0},
          limit: 1,
          diagnostics: observed.add,
        );
        expect(result.succeeded, isTrue);
        expect(result.total, 1);
        expect(result.hits.single.sessionId, eligible.id);
        expect(result.hits.single.messageId, original.id);
        expect(result.hits.single.text, 'Thursday is approved');
        expect(
          observed.single.candidates.single.documentId,
          ConversationIndexProjection.documentId(eligible.id, original.id),
        );
        expect(observed.single.candidates.single.keywordRank, isNull);
        expect(observed.single.candidates.single.vectorRank, 1);
        expect(observed.single.degradations, isEmpty);

        final firstPage = await wiring.conversationSearch.searchAdministrative(query, limit: 1);
        final largerPage = await wiring.conversationSearch.searchAdministrative(query, limit: 20);
        expect(firstPage.hits, hasLength(1));
        expect(largerPage.hits, hasLength(20));
        expect(firstPage.total, largerPage.total);
        expect(firstPage.total, 31);

        // Delete through the canonical store without the runtime observer to keep stale rows available.
        expect(await sessions.deleteSession(excluded.id), 1);
        expect(await wiring.conversationIndex.count(userId: 'owner'), 31);
        final inspection = ApiRouteTestClient(searchInspectionRoutes(conversations: wiring.conversationSearch).call);
        final inspected = await inspection.expectJsonObject(
          'POST',
          '/api/search/inspect',
          json: {'corpus': 'conversation', 'query': query, 'limit': 1},
        );
        expect((inspected['results'] as List).single, containsPair('messageId', original.id));
        final diagnostics = inspected['diagnostics'] as Map;
        expect((diagnostics['candidates'] as List).single, containsPair('vectorRank', 1));
        expect(diagnostics['unembeddedCount'], 0);
        expect(inspected.toString(), isNot(contains(excluded.id)));
        expect(inspected.toString(), isNot(contains('excluded decision')));
      } finally {
        await wiring.dispose();
      }
    });
  });

  test('lexical restart retires orphaned vectors without an embedding provider', () async {
    await withPostgresBackend((backend, _) async {
      final root = Directory.systemTemp.createTempSync('conversation_vector_retirement_');
      addTearDown(() => root.deleteSync(recursive: true));
      final config = DartclawConfig(server: ServerConfig(dataDir: root.path));
      await seedCanonicalMemory(config.workspaceDir);
      final sessions = SessionService(baseDir: config.sessionsDir);
      final messages = MessageService(baseDir: config.sessionsDir);
      final retained = await sessions.createSession();
      final deleted = await sessions.createSession();
      final documents = <String>[];
      for (final session in [retained, deleted]) {
        final message = await messages.insertMessage(sessionId: session.id, role: 'user', content: 'retirement target');
        documents.add(ConversationIndexProjection.documentId(session.id, message.id));
      }
      await messages.dispose();

      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      await PostgresSchemaGate.prepareVectorProjection(backend, databaseIdentity: backend.databaseIdentity);
      final lexical = PostgresFtsIndex(backend, table: PostgresFtsTable.conversationChunks, language: 'english');
      final vectors = PostgresVectorIndex(backend, table: VectorTable.conversationChunks);
      await lexical.upsert([
        for (final id in documents)
          SearchDocument(
            id: id,
            chunks: ['retirement target'],
            metadata: {'session_id': id.substring(0, id.lastIndexOf('/')), 'role': 'user'},
            timestamp: DateTime.utc(2026),
          ),
      ], userId: 'owner');
      await vectors.upsert([
        for (final id in documents)
          VectorRecord(
            documentId: id,
            chunkIndex: 0,
            contentHash: 'a' * 64,
            modelFingerprint: 'fixture',
            vector: const [1, 0],
          ),
      ], userId: 'owner');

      // Interruption after the canonical and lexical deletes leaves just the vector behind.
      await sessions.deleteSession(deleted.id);
      await lexical.delete([documents.last], userId: 'owner');
      final wiring = StorageWiring(
        config: config,
        eventBus: EventBus(),
        taskBackendFactory: (_) async => backend,
        embeddingProviderFactory: () => throw StateError('Lexical startup must not start an embedding provider'),
        exitFn: (code) => throw StateError('Unexpected exit $code'),
      );
      try {
        await wiring.wire();
        expect((await vectors.list(userId: 'owner')).map((record) => record.documentId), [documents.first]);
      } finally {
        await wiring.dispose();
      }
    });
  });

  test('hybrid evidence starts from projected records and follows changes without re-embedding labels', () async {
    await withPostgresBackend((backend, _) async {
      final dataDir = Directory.systemTemp.createTempSync('postgres_evidence_hybrid_');
      addTearDown(() => dataDir.deleteSync(recursive: true));
      final agent = AgentWorkspace.pinned(
        agentId: 'helper',
        directory: p.join(dataDir.path, 'agents/helper/workspace'),
      );
      final config = DartclawConfig(
        server: ServerConfig(dataDir: dataDir.path),
        agent: AgentConfig(
          definitions: [AgentDefinition(id: 'helper', description: 'Helper', prompt: 'Help.', workspace: agent)],
        ),
        search: const SearchConfig(backend: 'hybrid'),
      );
      await seedCanonicalMemory(config.workspaceDir);
      await WorkspaceService(dataDir: dataDir.path).prepareManagedAgents([agent]);
      await seedCanonicalMemory(agent.directory);
      final embedded = <String>[];
      final wiring = StorageWiring(
        config: config,
        eventBus: EventBus(),
        taskBackendFactory: (_) async => backend,
        embeddingProviderFactory: () => CallbackEmbeddingProvider(
          embedQuery: (query) async => query == 'rollout' ? [0, 1] : [1, 0],
          embedDocuments: (documents) async {
            embedded.addAll(documents);
            return [
              for (final document in documents)
                if (document.contains('rollout'))
                  [0, 1]
                else if (document.contains('Hidden') || document.contains('semantic'))
                  [1, 0]
                else if (document.contains('engineering'))
                  [0, -1]
                else
                  [1, 1],
            ];
          },
        ),
        exitFn: (code) => throw StateError('Unexpected exit $code'),
      );

      const source = 'git:release';
      const semantic = 'evidence:git%3Arelease:semantic';
      const lifecycle = 'evidence:git%3Arelease:lifecycle';
      EvidenceRecordInput record(String id, String body, List<String> labels) => EvidenceRecordInput(
        externalId: id,
        body: body,
        url: 'https://example.test/$id',
        author: 'Kim',
        createdAt: DateTime.utc(2026),
        domains: DomainLabels.parse(labels, field: 'domains'),
      );
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      final records = [
        for (var i = 0; i < 30; i++) record('sales-$i', 'Hidden release release $i', ['sales']),
        record('semantic', 'semantic marker', ['eng']),
        record('lifecycle', 'release initial', ['eng']),
        record('engineering-2', 'release engineering notes', ['eng']),
        record('engineering-3', 'release engineering signoff', ['eng']),
        record('mixed', 'release mixed', ['eng', 'sales']),
        record('public', 'release public', ['public']),
        record('unlabelled', 'release unlabelled', []),
      ];
      await EvidenceStore(backend).applyDrop(source: source, mode: EvidenceDropMode.snapshot, records: records);
      try {
        await wiring.wire();

        final vector = PostgresVectorIndex(backend, table: VectorTable.evidenceChunks);
        Future<List<VectorRecord>> storedVectors() => vector.list(userId: 'shared');
        expect(embedded, contains('semantic marker'));
        expect(await storedVectors(), hasLength(records.length));
        final authority = KnowledgeReadAuthority(
          kg: wiring.kg,
          evidence: wiring.evidence,
          mcpClients: const [],
          allowlistRows: GroupConfigResolver.fromChannelEntries({
            ChannelType.slack: [
              GroupEntry(
                id: 'C0ENG',
                domains: DomainLabels.parse(['eng'], field: 'domains'),
              ),
            ],
          }),
        );
        const owner = McpCallerContext(authorityId: 'owner', sourceEvent: 'test', deployment: true);
        final engineering = McpCallerContext(
          authorityId: 'owner',
          sourceEvent: 'test',
          turn: TurnProvenance.channel(
            channelType: ChannelType.slack,
            sessionKey: 'test',
            admittingRow: const AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0ENG'),
          ),
        );
        Future<Set<String>> evidenceHits(String query, McpCallerContext caller) async => (await authority.searchMemory(
          caller: caller,
          tool: 'memory_search',
          backend: wiring.searchBackendFor('owner'),
          query: query,
          limit: 5,
          userId: 'owner',
        )).where((hit) => hit.role == 'evidence').map((hit) => hit.locator).toSet();
        final engineeringHits = await evidenceHits('release', engineering);
        expect(engineeringHits, hasLength(5));
        expect(engineeringHits, contains(semantic));
        expect(
          engineeringHits,
          everyElement(
            isIn({
              semantic,
              lifecycle,
              'evidence:git%3Arelease:engineering-2',
              'evidence:git%3Arelease:engineering-3',
              'evidence:git%3Arelease:mixed',
              'evidence:git%3Arelease:public',
            }),
          ),
        );
        expect(
          (await wiring.searchBackendFor('agent:helper').search('release')).where((hit) => hit.role == 'evidence'),
          isEmpty,
        );

        final steady = records.where((record) => record.externalId != 'lifecycle').toList();
        await wiring.evidence.applyDrop(source: source, mode: EvidenceDropMode.snapshot, records: steady);
        expect((await storedVectors()).map((item) => item.documentId), isNot(contains(lifecycle)));
        expect(await evidenceHits('release', engineering), isNot(contains(lifecycle)));
        expect(await authority.readEvidence(owner, 'memory_read', lifecycle), isNull);
        final restored = record('lifecycle', 'rollout revised', ['eng']);
        await wiring.evidence.applyDrop(
          source: source,
          mode: EvidenceDropMode.snapshot,
          records: [...steady, restored],
        );
        expect(await evidenceHits('rollout', engineering), contains(lifecycle));
        expect((await authority.readEvidence(owner, 'memory_read', lifecycle))?.body, 'rollout revised');
        expect(await evidenceHits('release', engineering), isNot(contains(lifecycle)));
        final retained = (await storedVectors()).singleWhere((item) => item.documentId == lifecycle);
        final embeddingsBeforeRelabel = embedded.length;
        await wiring.evidence.applyDrop(
          source: source,
          mode: EvidenceDropMode.append,
          records: [
            record('lifecycle', restored.body, ['sales']),
          ],
        );
        expect((await storedVectors()).singleWhere((item) => item.documentId == lifecycle), retained);
        expect(embedded, hasLength(embeddingsBeforeRelabel));
        expect(await evidenceHits('rollout', engineering), isNot(contains(lifecycle)));
        expect(await authority.readEvidence(engineering, 'memory_read', lifecycle), isNull);
        expect(await evidenceHits('rollout', owner), contains(lifecycle));
      } finally {
        await wiring.dispose();
      }
    });
  });

  test('PostgreSQL hybrid wiring activates both vector corpora on one backend', () async {
    await withPostgresBackend((backend, _) async {
      final dataDir = Directory.systemTemp.createTempSync('postgres_hybrid_wiring_');
      final config = DartclawConfig(
        server: ServerConfig(dataDir: dataDir.path),
        database: const DatabaseConfig(),
        search: const SearchConfig(backend: 'hybrid'),
      );
      await seedCanonicalMemory(
        config.workspaceDir,
        topics: const {
          'preferences': ['memoryneedle prefers tea'],
        },
      );
      final session = await SessionService(baseDir: config.sessionsDir).createSession();
      final messages = MessageService(baseDir: config.sessionsDir);
      final message = await messages.insertMessage(
        sessionId: session.id,
        role: 'user',
        content: 'conversationneedle prefers coffee',
      );
      await messages.dispose();

      var taskFactoryCalls = 0;
      var providers = 0;
      var providerDisposals = 0;
      final wiring = StorageWiring(
        config: config,
        eventBus: EventBus(),
        taskBackendFactory: (_) async {
          taskFactoryCalls++;
          return backend;
        },
        embeddingProviderFactory: () {
          providers++;
          return CallbackEmbeddingProvider(dispose: () async => providerDisposals++);
        },
        exitFn: (code) => throw StateError('Unexpected exit $code'),
      );
      try {
        await wiring.wire();

        expect(taskFactoryCalls, 1);
        expect(providers, 1);
        expect(await wiring.memoryMissingVectorCount(), 0);
        expect(await wiring.conversationMissingVectorCount(), 0);
        final memoryHits = await wiring.inspectMemorySearch('memoryneedle');
        expect(memoryHits!.single.chunk, contains('memoryneedle'));
        expect((await wiring.conversationSearch.search('conversationneedle')).single.messageId, message.id);

        final memoryRows = await PostgresVectorIndex(backend, table: VectorTable.memoryChunks).list(userId: 'owner');
        final conversationRows = await PostgresVectorIndex(
          backend,
          table: VectorTable.conversationChunks,
        ).list(userId: 'owner');
        expect(memoryRows.map((row) => row.documentId), [memoryHits.single.id]);
        expect(conversationRows.map((row) => row.documentId), [
          ConversationIndexProjection.documentId(message.sessionId, message.id),
        ]);
        expect(File(config.dartclawDbPath).existsSync(), isFalse);
        expect(File(p.join(config.server.dataDir, 'search.db')).existsSync(), isFalse);
        expect(File(config.vectorsDbPath).existsSync(), isFalse);
      } finally {
        await wiring.dispose();
        expect(providerDisposals, 1);
        await expectLater(() => backend.query('SELECT 1'), throwsStateError);
        if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
      }
    });
  });
}
