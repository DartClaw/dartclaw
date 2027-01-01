@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show OperatorRecovery, WorkspaceService;
import 'package:dartclaw_runtime/src/auth/request_auth_context.dart';
import 'package:dartclaw_runtime/src/memory/memory_status_service.dart';
import 'package:dartclaw_runtime/src/api/search_inspection_routes.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart' show McpCallerContext;
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../api/api_test_helpers.dart';

void main() {
  test('administrator retrieval covers each principal and shared evidence independently', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown, hybrid: true);
    final agent = AgentWorkspace.pinned(
      agentId: 'helper',
      directory: p.join(fixture.root.path, 'agents/helper/workspace'),
    );
    final config = DartclawConfig(
      server: ServerConfig(dataDir: fixture.root.path),
      agent: AgentConfig(
        definitions: [AgentDefinition(id: 'helper', description: 'Helper', prompt: 'Help.', workspace: agent)],
      ),
      search: const SearchConfig(backend: 'hybrid'),
    );
    final backend = await fixture.open(initialize: true, hybrid: true);
    await seedCanonicalMemory(config.workspaceDir);
    await WorkspaceService(dataDir: fixture.root.path).prepareManagedAgents([agent]);
    await seedCanonicalMemory(
      agent.directory,
      topics: const {
        'private': ['private helper note'],
      },
    );
    final originals = PostgresConversations(backend, language: 'english');
    final thread = await SessionService(
      baseDir: config.sessionsDir,
      conversations: originals,
    ).createSession(workspace: agent);
    await MessageService(
      baseDir: config.sessionsDir,
      conversations: originals,
    ).insertMessage(sessionId: thread.id, role: 'user', content: 'private conversation');
    final wiring = StorageWiring(
      config: config,
      eventBus: EventBus(),
      taskBackendFactory: (_) async => backend,
      embeddingProviderFactory: () => const CallbackEmbeddingProvider(),
      exitFn: (code) => fail('Unexpected exit $code'),
    );
    await wiring.wire();
    addTearDown(wiring.dispose);
    await wiring.evidence.applyDrop(
      source: 'git:internal',
      mode: EvidenceDropMode.snapshot,
      records: [
        EvidenceRecordInput(
          externalId: 'restricted',
          body: 'private research',
          url: 'https://example.test/record',
          author: 'Jo',
          createdAt: DateTime.utc(2026),
          domains: DomainLabels.parse(['eng'], field: 'domains'),
        ),
      ],
    );
    await wiring.idle;
    final status = MemoryStatusService(
      workspaceDir: config.workspaceDir,
      config: config,
      kvService: wiring.kvService,
      memoryMissingVectorCount: wiring.memoryMissingVectorCount,
      conversationMissingVectorCount: wiring.conversationMissingVectorCount,
      retrievalCurrent: wiring.retrievalCurrent,
    );
    final operator = OperatorRecovery(backend, config);
    Request request() => Request('POST', Uri.parse('http://localhost/api/operator/status'), body: '{}');
    Future<void> check(String expected) async {
      final response = await operator.handle(withAdminAuthContext(request()), status);
      expect(response.statusCode, 200);
      final body = await response.readAsString();
      expect(body, isNot(contains('helper')));
      expect(body, isNot(contains('private')));
      expect(body, isNot(contains('git:internal')));
      expect(jsonDecode(body)['Retrieval'], expected);
      expect(await wiring.memoryMissingVectorCount(), 0);
      expect(await wiring.conversationMissingVectorCount(), 0);
    }

    expect((await operator.handle(request(), status)).statusCode, 403);
    await check('current');
    for (final (table, principal) in [
      ('evidence_vectors', 'shared'),
      ('memory_vectors', agent.storagePrincipal),
      ('conversation_vectors', agent.storagePrincipal),
    ]) {
      final hash = (await backend.query('SELECT content_hash FROM $table WHERE user_id=?', [
        principal,
      ])).single['content_hash'];
      expect(await backend.execute("UPDATE $table SET content_hash='old' WHERE user_id=?", [principal]), 1);
      await check('incomplete');
      expect(await backend.execute('UPDATE $table SET content_hash=? WHERE user_id=?', [hash, principal]), 1);
      await check('current');
    }
    await backend.execute('ALTER TABLE evidence_chunks RENAME TO inaccessible_chunks');
    await check('unavailable');
  });

  test('administrator retrieval counts vectors in storage beyond the statement parameter limit', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown, hybrid: true);
    final proxy = await PostgresWireCut.listen(PostgresCut.commitReply);
    addTearDown(proxy.close);
    final config = DartclawConfig(
      server: ServerConfig(dataDir: fixture.root.path),
      search: const SearchConfig(backend: 'hybrid'),
    );
    final backend = await fixture.open(
      dsn: Uri.parse(fixture.dsn).replace(port: proxy.port).toString(),
      initialize: true,
      hybrid: true,
    );
    await seedCanonicalMemory(config.workspaceDir);
    final wiring = StorageWiring(
      config: config,
      eventBus: EventBus(),
      taskBackendFactory: (_) async => backend,
      embeddingProviderFactory: () => const CallbackEmbeddingProvider(),
      exitFn: (code) => fail('Unexpected exit $code'),
    );
    await wiring.wire();
    addTearDown(wiring.dispose);
    await wiring.evidence.applyDrop(
      source: 'git:bulk',
      mode: EvidenceDropMode.snapshot,
      records: [
        EvidenceRecordInput(
          externalId: 'original',
          body: 'archived research',
          url: 'https://example.test/record',
          author: 'Jo',
          createdAt: DateTime.utc(2026),
          domains: DomainLabels.empty,
        ),
      ],
    );
    await wiring.idle;
    final observer = await fixture.observe();
    final measured = <int, (bool?, int)>{};
    var seeded = 0;
    for (final documents in [1000, 70000]) {
      for (final (table, id, columns) in [
        ('evidence_chunks', 'locator', 'user_id,text,chunk_index,created_at,url,author,domains,content_tsv'),
        ('evidence_vectors', 'document_id', 'user_id,chunk_index,content_hash,model_fingerprint,dimension,embedding'),
      ]) {
        await observer.execute(
          """INSERT INTO $table($id,$columns) SELECT $id||'-copy-'||i,$columns
             FROM $table CROSS JOIN generate_series(?::int,?::int) i WHERE $id NOT LIKE '%-copy-%'""",
          [seeded + 1, documents],
        );
        await observer.execute('ANALYZE $table');
      }
      seeded = documents;
      final before = proxy.responseBytes;
      final elapsed = Stopwatch()..start();
      final current = await wiring.retrievalCurrent();
      measured[documents] = (current, proxy.responseBytes - before);
      print(
        'Documents=$documents current=$current ${measured[documents]!.$2} bytes '
        '${elapsed.elapsedMilliseconds} ms, process ${ProcessInfo.currentRss ~/ (1024 * 1024)} MB',
      );
    }
    for (final MapEntry(key: documents, value: (current, bytes)) in measured.entries) {
      expect(current, isTrue, reason: '$documents documents');
      expect(bytes, inInclusiveRange(1, 16 * 1024), reason: '$documents documents');
    }

    const one = "WHERE document_id LIKE '%-copy-70000'";
    for (final (problem, change) in [
      ('changed text', "UPDATE evidence_vectors SET content_hash='old' $one"),
      ('other model', "UPDATE evidence_vectors SET model_fingerprint='other' $one"),
      ('missing vector', 'DELETE FROM evidence_vectors $one'),
    ]) {
      final original = await observer.query('SELECT content_hash,model_fingerprint FROM evidence_vectors $one');
      expect(await observer.execute(change), 1);
      expect(await wiring.retrievalCurrent(), isFalse, reason: problem);
      await observer.execute('UPDATE evidence_vectors SET content_hash=?,model_fingerprint=? $one', [
        original.single['content_hash'],
        original.single['model_fingerprint'],
      ]);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  for (final (mode, failure, expected) in [
    for (final mode in ['lexical', 'hybrid']) ...[
      (mode, 'no', 'current'),
      (mode, 'conversation', 'unavailable'),
      (mode, 'workspace', 'unavailable'),
      (mode, 'index', 'incomplete'),
    ],
  ]) {
    test('administrator $mode retrieval is $expected after $failure startup failure', () async {
      final hybrid = mode == 'hybrid';
      final fixture = await TestPostgresInstallation.create(addTearDown, hybrid: hybrid);
      final agent = AgentWorkspace.pinned(
        agentId: 'helper',
        directory: p.join(fixture.root.path, 'agents/helper/workspace'),
      );
      final config = DartclawConfig(
        server: ServerConfig(dataDir: fixture.root.path),
        agent: AgentConfig(
          definitions: [AgentDefinition(id: 'helper', description: 'Helper', prompt: 'Help.', workspace: agent)],
        ),
        search: SearchConfig(backend: mode),
      );
      final backend = await fixture.open(initialize: true, hybrid: hybrid);
      await seedCanonicalMemory(config.workspaceDir);
      await WorkspaceService(dataDir: fixture.root.path).prepareManagedAgents([agent]);
      final originals = PostgresConversations(backend, language: 'english');
      final thread = await SessionService(
        baseDir: config.sessionsDir,
        conversations: originals,
      ).createSession(workspace: agent);
      await MessageService(
        baseDir: config.sessionsDir,
        conversations: originals,
      ).insertMessage(sessionId: thread.id, role: 'user', content: 'private conversation');
      if (failure != 'workspace') {
        await seedCanonicalMemory(
          agent.directory,
          topics: const {
            'private': ['private helper note'],
          },
        );
      }
      if (failure == 'conversation') {
        await backend.execute('DELETE FROM conversation_chunks');
        await backend.execute('ALTER TABLE conversation_chunks ADD CONSTRAINT refuse_index CHECK (false)');
      } else if (failure == 'index') {
        await backend.execute(
          "ALTER TABLE memory_chunks ADD CONSTRAINT refuse_index CHECK (user_id<>'${agent.storagePrincipal}')",
        );
      } else if (failure == 'workspace') {
        await File(p.join(agent.directory, 'MEMORY.md'))
            .writeAsString('## general\n- [2026-08-10 10:00] Preview dialect fact\n');
        await File(p.join(agent.directory, 'learnings.md')).writeAsString('- [2026-08-10 10:00] Preview learning\n');
      }
      final wiring = StorageWiring(
        config: config,
        eventBus: EventBus(),
        taskBackendFactory: (_) async => backend,
        embeddingProviderFactory: () => const CallbackEmbeddingProvider(),
        exitFn: (code) => fail('Unexpected exit $code'),
      );
      await wiring.wire();
      addTearDown(wiring.dispose);
      await wiring.idle;
      expect(await wiring.retrievalCurrent(), switch (expected) {
        'current' => isTrue,
        'incomplete' => isFalse,
        _ => isNull,
      });
      final response = await OperatorRecovery(backend, config).handle(
        withAdminAuthContext(Request('POST', Uri.parse('http://localhost/api/operator/status'), body: '{}')),
        MemoryStatusService(
          workspaceDir: config.workspaceDir,
          config: config,
          kvService: wiring.kvService,
          retrievalCurrent: wiring.retrievalCurrent,
        ),
      );
      final body = await response.readAsString();
      expect(jsonDecode(body), allOf(containsPair('Index', 'healthy'), containsPair('Retrieval', expected)));
      expect(body, isNot(contains('helper')));
    });
  }

  test('serves lexical hits during embedding failure', () async {
    final (fixture, config, owner) = await _installation();
    final paused = Completer<void>();
    final release = Completer<void>();
    final wiring = StorageWiring(
      config: config,
      eventBus: EventBus(),
      taskBackendFactory: (_) async => owner,
      embeddingProviderFactory: () => CallbackEmbeddingProvider(
        embedDocuments: (texts) async {
          expect(texts.length, lessThanOrEqualTo(16));
          if (texts.any((text) => text.contains('laggingmarker'))) {
            if (!paused.isCompleted) paused.complete();
            await release.future;
            return const [
              [double.nan],
            ];
          }
          return List.filled(texts.length, const [1, 0]);
        },
        embedQuery: (_) async => throw StateError('provider unavailable'),
      ),
      exitFn: (code) => fail('Unexpected exit $code'),
    );
    await wiring.wire();
    addTearDown(wiring.dispose);
    final observer = await fixture.observe();
    final domains = DomainLabels.parse(['eng'], field: 'domains');
    final records = [
      for (var i = 0; i < 18; i++)
        EvidenceRecordInput(
          externalId: 'change-$i',
          body: 'laggingmarker $i',
          url: 'https://example.test/$i',
          author: 'Jo',
          createdAt: DateTime.utc(2026),
          domains: domains,
        ),
    ];
    final commit = wiring.evidence.applyDrop(source: 'git:pause', mode: EvidenceDropMode.append, records: records);
    try {
      await paused.future.timeout(const Duration(seconds: 5));
      expect((await commit.timeout(const Duration(seconds: 2))).inserted, 18);
      expect(
        await observer.query("SELECT locator FROM evidence_chunks WHERE text LIKE 'laggingmarker%'"),
        hasLength(18),
      );
      final diagnostics = <SearchDiagnostics>[];
      final hits = await wiring.evidenceSearch(
        'laggingmarker',
        limit: 5,
        anyLabelOf: domains,
        diagnostics: diagnostics.add,
      );
      expect(hits, hasLength(5));
      expect(diagnostics.single.degradations.single.reason, 'embeddingFailure');
      expect(await wiring.evidenceSearch('laggingmarker', limit: 5, anyLabelOf: DomainLabels.empty), isEmpty);
    } finally {
      release.complete();
    }
    await wiring.dispose();
    expect(await observer.query('SELECT document_id FROM evidence_vectors'), isEmpty);
    expect(await observer.query('SELECT locator FROM evidence_chunks'), hasLength(18));
  });

  test('replacement resumes missing batches and rejects retired writer publications', () async {
    final (fixture, config, owner) = await _installation();
    final observer = await fixture.observe();
    final eng = DomainLabels.parse(['eng'], field: 'domains');
    final ops = DomainLabels.parse(['ops'], field: 'domains');
    const source = 'git:replacement';
    EvidenceRecordInput record(String id, String text, DomainLabels domains) => EvidenceRecordInput(
      externalId: id,
      body: text,
      url: 'https://example.test/$id',
      author: 'Jo',
      createdAt: DateTime.utc(2026),
      domains: domains,
    );
    final originals = [for (var i = 0; i < 19; i++) record('item${i.toString().padLeft(2, '0')}', 'original $i', eng)];
    await EvidenceStore(owner).applyDrop(source: source, mode: EvidenceDropMode.snapshot, records: originals);
    final conversations = PostgresConversations(owner, language: 'english');
    final sessions = SessionService(baseDir: config.sessionsDir, conversations: conversations);
    final session = await sessions.createSession();
    await MessageService(
      baseDir: config.sessionsDir,
      conversations: conversations,
    ).insertMessage(sessionId: session.id, role: 'user', content: 'clearedlifetime');
    final paused = Completer<void>();
    final response = Completer<void>();
    final calls = <String>[];
    Future<StorageWiring> boot(PostgresBackend backend, CallbackEmbeddingProvider provider) async {
      final wiring = StorageWiring(
        config: config,
        eventBus: EventBus(),
        taskBackendFactory: (_) async => backend,
        embeddingProviderFactory: () => provider,
        exitFn: (code) => fail('Unexpected exit $code'),
      );
      await wiring.wire();
      return wiring;
    }

    final initial = await boot(owner, const CallbackEmbeddingProvider(modelFingerprint: 'prior'));
    await initial.idle;
    final vectors = PostgresVectorIndex(observer, table: VectorTable.evidenceChunks);
    expect(await vectors.list(userId: 'shared'), hasLength(19));
    expect(await observer.query('SELECT document_id FROM conversation_vectors'), hasLength(1));
    await initial.dispose();
    final serving = await fixture.open(hybrid: true);
    final previous = await boot(
      serving,
      CallbackEmbeddingProvider(
        modelFingerprint: 'next',
        embedDocuments: (texts) async {
          if (texts.any((text) => text.startsWith('original '))) {
            calls.addAll(texts);
            if (calls.length > 16) {
              paused.complete();
              await response.future;
            }
          }
          return List.filled(texts.length, const [1, 0]);
        },
      ),
    );
    try {
      await paused.future.timeout(const Duration(seconds: 5));
      expect(await vectors.list(userId: 'shared'), hasLength(16));
      await serving.close();
      final next = await fixture.open(hybrid: true);
      await EvidenceStore(next).applyDrop(
        source: source,
        mode: EvidenceDropMode.snapshot,
        records: [...originals.take(16), record('item16', 'corrected', eng), record('item17', 'original 17', ops)],
      );
      final reopened = SessionService(
        baseDir: config.sessionsDir,
        conversations: PostgresConversations(next, language: 'english'),
      );
      await reopened.clearCurrentLifetime(
        session.id,
        await reopened.getConversationState(session.id),
        DateTime.timestamp(),
      );
      final received = <String>[];
      final replacement = await boot(
        next,
        CallbackEmbeddingProvider(
          modelFingerprint: 'next',
          embedQuery: (_) async => [0, 1],
          embedDocuments: (texts) async {
            received.addAll(texts);
            return [
              for (final text in texts) text == 'corrected' ? [0, 1] : [1, 0],
            ];
          },
        ),
      );
      addTearDown(replacement.dispose);
      response.complete();
      await previous.dispose();
      await replacement.idle;
      expect(received, unorderedEquals(['corrected', 'original 17']));
      expect(await vectors.list(userId: 'shared'), hasLength(18));
      final hits = await replacement.evidenceSearch('unrelatedquery', limit: 3, anyLabelOf: eng);
      expect(hits.single.id, const EvidenceLocator(source, 'item16').toString());
      final installed = PostgresVectorIndex(next, table: VectorTable.evidenceChunks);
      final current = (await installed.list(userId: 'shared', documentIds: {hits.single.id})).single;
      await expectLater(
        installed.upsert([
          VectorRecord(
            documentId: current.documentId,
            chunkIndex: 0,
            contentHash: 'obsolete',
            modelFingerprint: 'previous',
            vector: const [1, 0],
          ),
        ], userId: 'shared'),
        throwsStateError,
      );
      expect((await installed.list(userId: 'shared', documentIds: {hits.single.id})).single, current);
      expect(await replacement.evidenceSearch('unrelatedquery', limit: 3, anyLabelOf: ops), isEmpty);
      // An obsolete top score must not consume the only admitted rank.
      final stale = const EvidenceLocator(source, 'item00').toString();
      await observer.execute("UPDATE evidence_vectors SET content_hash='old',embedding='[0,1]' WHERE document_id=?", [
        stale,
      ]);
      expect(await installed.search([0, 1], userId: 'shared', modelFingerprint: 'next', limit: 1, anyLabelOf: eng), [
        isA<VectorMatch>().having((r) => r.documentId, 'current locator', hits.single.id),
      ]);
      await observer.execute("UPDATE evidence_vectors SET model_fingerprint='retired' WHERE document_id=?", [
        hits.single.id,
      ]);
      expect(await replacement.evidenceSearch('unrelatedquery', limit: 3, anyLabelOf: eng), isEmpty);
      await observer.execute(
        "UPDATE evidence_vectors SET model_fingerprint='next',dimension=3,embedding='[0,1,0]' WHERE document_id=?",
        [hits.single.id],
      );
      expect(await replacement.evidenceSearch('unrelatedquery', limit: 3, anyLabelOf: eng), isEmpty);
      expect(await observer.query('SELECT document_id FROM conversation_vectors'), isEmpty);
    } finally {
      if (!response.isCompleted) response.complete();
    }
  });

  test('ranks semantic-only originals within the admitted PostgreSQL lifetime', () async {
    final (_, config, backend) = await _installation();
    final sessions = SessionService(
      baseDir: config.sessionsDir,
      conversations: PostgresConversations(backend, language: 'english'),
    );
    final messages = MessageService(
      baseDir: config.sessionsDir,
      conversations: PostgresConversations(backend, language: 'english'),
    );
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
      await wiring.idle;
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

      // The canonical delete retires the index rows even without the runtime observer.
      expect(await sessions.deleteSession(excluded.id), 1);
      expect(await wiring.conversationIndex.count(userId: 'owner'), 1);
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

  test('lexical restart retires orphaned vectors without an embedding provider', () async {
    final (fixture, _, owner) = await _installation();
    await owner.close();
    final backend = await fixture.open();
    final config = DartclawConfig(server: ServerConfig(dataDir: fixture.root.path));
    final sessions = SessionService(
      baseDir: config.sessionsDir,
      conversations: PostgresConversations(backend, language: 'english'),
    );
    final messages = MessageService(
      baseDir: config.sessionsDir,
      conversations: PostgresConversations(backend, language: 'english'),
    );
    final retained = await sessions.createSession();
    final deleted = await sessions.createSession();
    final documents = <String>[];
    for (final session in [retained, deleted]) {
      final message = await messages.insertMessage(sessionId: session.id, role: 'user', content: 'retirement target');
      documents.add(ConversationIndexProjection.documentId(session.id, message.id));
    }
    await messages.dispose();

    final lexical = PostgresFtsIndex(backend, table: PostgresFtsTable.conversationChunks, language: 'english');
    final vectors = PostgresVectorIndex(backend, table: VectorTable.conversationChunks);
    await vectors.upsert([
      for (final id in documents)
        VectorRecord(
          documentId: id,
          chunkIndex: 0,
          contentHash: sha256.convert(utf8.encode('retirement target')).toString(),
          modelFingerprint: 'fixture',
          vector: const [1, 0],
        ),
    ], userId: 'owner');

    // Without its original and its chunk, only the vector is left behind.
    await backend.execute('DELETE FROM messages WHERE session_id=?', [deleted.id]);
    await lexical.delete([documents.last], userId: 'owner');
    expect(await vectors.list(userId: 'owner'), hasLength(2));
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

  test('hybrid evidence starts from projected records and follows changes without re-embedding labels', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown, hybrid: true);
    final backend = await fixture.open(initialize: true, hybrid: true);
    final dataDir = fixture.root;
    final agent = AgentWorkspace.pinned(agentId: 'helper', directory: p.join(dataDir.path, 'agents/helper/workspace'));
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
      await wiring.idle;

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
      await wiring.idle;
      expect((await storedVectors()).map((item) => item.documentId), isNot(contains(lifecycle)));
      expect(await evidenceHits('release', engineering), isNot(contains(lifecycle)));
      expect(await authority.readEvidence(owner, 'memory_read', lifecycle), isNull);
      final restored = record('lifecycle', 'rollout revised', ['eng']);
      await wiring.evidence.applyDrop(source: source, mode: EvidenceDropMode.snapshot, records: [...steady, restored]);
      await wiring.idle;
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
      await wiring.idle;
      expect((await storedVectors()).singleWhere((item) => item.documentId == lifecycle), retained);
      expect(embedded, hasLength(embeddingsBeforeRelabel));
      expect(await evidenceHits('rollout', engineering), isNot(contains(lifecycle)));
      expect(await authority.readEvidence(engineering, 'memory_read', lifecycle), isNull);
      expect(await evidenceHits('rollout', owner), contains(lifecycle));
    } finally {
      await wiring.dispose();
    }
  });

  test('PostgreSQL hybrid wiring activates both vector corpora on one backend', () async {
    final (_, config, backend) = await _installation();
    await seedCanonicalMemory(
      config.workspaceDir,
      topics: const {
        'preferences': ['memoryneedle prefers tea'],
      },
    );
    final session = await SessionService(
      baseDir: config.sessionsDir,
      conversations: PostgresConversations(backend, language: 'english'),
    ).createSession();
    final messages = MessageService(
      baseDir: config.sessionsDir,
      conversations: PostgresConversations(backend, language: 'english'),
    );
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
      await wiring.idle;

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
    }
  });

  test('indexes one appended message without reading prior submissions', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown, hybrid: true);
    final proxy = await PostgresWireCut.listen(PostgresCut.commitReply);
    addTearDown(proxy.close);
    final config = DartclawConfig(
      server: ServerConfig(dataDir: fixture.root.path),
      search: const SearchConfig(backend: 'hybrid'),
    );
    final backend = await fixture.open(
      dsn: Uri.parse(fixture.dsn).replace(port: proxy.port).toString(),
      initialize: true,
      hybrid: true,
    );
    await seedCanonicalMemory(config.workspaceDir);
    final wiring = StorageWiring(
      config: config,
      eventBus: EventBus(),
      taskBackendFactory: (_) async => backend,
      embeddingProviderFactory: () => const CallbackEmbeddingProvider(),
      exitFn: (code) => fail('Unexpected exit $code'),
    );
    await wiring.wire();
    addTearDown(wiring.dispose);
    final observer = await fixture.observe();
    final (sessions, messages) = (wiring.sessions, wiring.messages);
    const hidden = {'removed': '11111111-1111-4111-8111-111111111111', 'held': '22222222-2222-4222-8222-222222222222'};
    ConversationSubmissionClaim claim(String id, ConversationWorkState state, DateTime at) =>
        ConversationSubmissionClaim(
          submissionId: id,
          revisionId: '$id-revision',
          messageId: hidden[id]!,
          queueId: '$id-queue',
          payloadDigest: 'sha256:$id',
          message: 'request $id',
          commitState: SubmissionCommitState.committed,
          workState: state,
          createdAt: at,
          updatedAt: at,
        );
    for (final pairs in [100, 10000]) {
      final session = await sessions.createSession();
      final at = DateTime.utc(2026);
      Future<void> admit(String id) async => sessions.updateConversationState(
        session.id,
        (await sessions.getConversationState(session.id)).put(claim(id, ConversationWorkState.queued, at)),
        original: (claim: claim(id, ConversationWorkState.queued, at), metadata: jsonEncode({'submissionId': id})),
      );
      await admit('removed');
      await sessions.updateConversationState(
        session.id,
        (await sessions.getConversationState(session.id)).put(claim('removed', ConversationWorkState.removed, at)),
      );
      await admit('held');
      await sessions.updateConversationState(
        session.id,
        (await sessions.getConversationState(session.id))
            .put(claim('held', ConversationWorkState.held, at.add(const Duration(minutes: 1)))),
      );
      expect((await sessions.getDispatchState(session.id)).submissions.single.submissionId, 'held');
      await observer.execute(
        """INSERT INTO messages(session_id,lifetime,id,cursor,role,content,created_at)
           SELECT ?,0,'older'||i,i+2,'user','older','2026-01-01T00:00:00.000000Z' FROM generate_series(1,?::int) i""",
        [session.id, pairs],
      );
      await observer.execute('UPDATE sessions SET last_cursor=? WHERE id=?', [pairs + 2, session.id]);
      await observer.execute(
        """INSERT INTO conversation_work(session_id,lifetime,submission_id,request_id,claim)
           SELECT session_id,0,'prior'||i,'older'||i,(claim::jsonb || jsonb_build_object(
             'submissionId','prior'||i,'messageId','older'||i,'workState','completed',
             'message',repeat(md5(i::text),case when i=1 then 262145 else 32 end)))::text
           FROM conversation_work CROSS JOIN generate_series(1,?::int) i WHERE session_id=? AND submission_id='held'""",
        [pairs, session.id],
      );

      final before = proxy.responseBytes;
      final answer = await messages.insertMessage(sessionId: session.id, role: 'assistant', content: 'indexed answer');
      await wiring.idle;
      final bytes = proxy.responseBytes - before;
      print('Prior submissions=$pairs indexed append $bytes bytes');
      expect(bytes, inInclusiveRange(1, 64 * 1024));
      for (final id in hidden.values) {
        messages.publishMessage((await messages.getMessage(session.id, id))!);
      }
      await wiring.idle;
      expect(
        (await observer.query('SELECT document_id FROM conversation_vectors WHERE document_id LIKE ?', [
          '${session.id}/%',
        ])).map((row) => row['document_id']),
        [ConversationIndexProjection.documentId(session.id, answer.id)],
      );
    }
  });
}

Future<(TestPostgresInstallation, DartclawConfig, PostgresBackend)> _installation() async {
  final fixture = await TestPostgresInstallation.create(addTearDown, hybrid: true);
  final config = DartclawConfig(
    server: ServerConfig(dataDir: fixture.root.path),
    search: const SearchConfig(backend: 'hybrid'),
  );

  final owner = await fixture.open(initialize: true, hybrid: true);
  await seedCanonicalMemory(config.workspaceDir);
  return (fixture, config, owner);
}
