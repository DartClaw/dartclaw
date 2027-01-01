@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_cli/src/commands/rebuild_index_command.dart';
import 'package:dartclaw_cli/src/commands/cleanup_command.dart';
import 'package:dartclaw_cli/src/runner.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show WorkspaceService, InstallationOpener;
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show seedCanonicalMemory, CallbackEmbeddingProvider, TestPostgresInstallation;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'installation_live_support.dart';
import 'installed_server_fixture.dart';

void main() {
  test('installed rebuild uses the serving authority', () async {
    await InstalledServer.compile(workflow: true);
    final hybrid = _vectorEnabled;
    final fixture = await TestPostgresInstallation.create(addTearDown, hybrid: hybrid);
    final endpoint = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => endpoint.close(force: true));
    final sent = <String>[];
    endpoint.listen((request) async {
      final data = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      final inputs = (data['input'] as List).cast<String>();
      sent.addAll(inputs);
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'data': [
            for (var index = 0; index < inputs.length; index++)
              {
                'index': index,
                'embedding': [1, 0],
              },
          ],
        }),
      );
      await request.response.close();
    });
    final url = Uri.parse('http://127.0.0.1:${endpoint.port}/v1/embeddings');
    final app = await InstalledServer.create(fixture, hybrid: hybrid, embedding: hybrid ? url : null);
    final config = installationConfig(fixture);
    await seedCanonicalMemory(
      config.workspaceDir,
      topics: const {
        'updates': ['durablemarker operator record'],
      },
    );
    final owner = await fixture.open(hybrid: hybrid);
    final history = PostgresConversations(owner, language: config.database.ftsLanguage);
    final sessions = SessionService(baseDir: app.sessions.path, conversations: history);
    final durable = await sessions.createSession();
    final originals = MessageService(baseDir: app.sessions.path, conversations: history);
    final original = await originals.insertMessage(
      sessionId: durable.id,
      role: 'user',
      content: 'durablemarker official transcript',
    );
    final legacy = SessionService(baseDir: app.sessions.path);
    final orphan = await legacy.createSession();
    await MessageService(baseDir: app.sessions.path)
        .insertMessage(sessionId: orphan.id, role: 'user', content: 'orphanlegacytoken');
    final eng = DomainLabels.parse(['eng'], field: 'domains');
    await EvidenceStore(owner).applyDrop(
      source: 'git:offline',
      mode: EvidenceDropMode.append,
      records: [
        EvidenceRecordInput(
          externalId: 'live',
          body: 'durablemarker offline evidence',
          url: 'https://example.test/row',
          author: 'Jo',
          createdAt: DateTime.utc(2026),
          domains: eng,
        ),
      ],
    );
    await originals.dispose();
    await owner.close();
    await app.start();
    final observer = await fixture.observe();
    for (final table in ['conversation_chunks', 'memory_chunks', 'evidence_chunks']) {
      await observer.execute('DELETE FROM "$table"');
    }
    final before = await databaseSnapshot(observer);
    for (final workflow in [false, true]) {
      final refused = await app.command(['rebuild-index'], workflow: workflow);
      expect(refused.exitCode, 1, reason: '${refused.stdout} ${refused.stderr}');
      expect('${refused.stdout} ${refused.stderr}', contains('serving instance owns'));
      expect(await databaseSnapshot(observer), before);
    }
    await app.close();
    for (final workflow in [false, true]) {
      for (final name in ['conversation', 'memory', 'evidence']) {
        await observer.execute('DELETE FROM ${name}_chunks');
        if (hybrid) await observer.execute('DELETE FROM ${name}_vectors');
      }
      sent.clear();
      final rebuilt = await app.command(['rebuild-index'], workflow: workflow);
      expect(rebuilt.exitCode, 0, reason: '${rebuilt.stdout} ${rebuilt.stderr}');
      final roles = {
        PostgresFtsTable.memoryChunks: 'owner',
        PostgresFtsTable.conversationChunks: 'owner',
        PostgresFtsTable.evidenceChunks: EvidenceProjection.userId,
      };
      for (final entry in roles.entries) {
        final lexical = PostgresFtsIndex(observer, table: entry.key, language: config.database.ftsLanguage);
        expect(await lexical.search('orphanlegacytoken', userId: entry.value), isEmpty);
        expect(await lexical.search('durablemarker', userId: entry.value), hasLength(1));
      }
      if (hybrid) {
        expect(sent.join(' '), contains('durablemarker official transcript'));
        expect(sent.join(' '), isNot(contains('orphanlegacytoken')));
        for (final name in ['conversation', 'memory', 'evidence']) {
          expect(await observer.query('SELECT document_id FROM ${name}_vectors'), isNotEmpty);
        }
      }
      expect(await observer.query('SELECT id FROM messages'), [
        {'id': original.id},
      ]);
    }
    await app.start();
    expect(await app.get('/api/sessions/${durable.id}/messages'), contains(original.content));
    await app.close();
  }, timeout: const Timeout(Duration(minutes: 2)));

  if (_vectorEnabled) {
    test('offline repair resumes only missing installed evidence vectors', () async {
      final fixture = await TestPostgresInstallation.create(addTearDown, hybrid: true);
      final plain = installationConfig(fixture);
      final settings = DartclawConfig(
        server: plain.server,
        database: plain.database,
        search: const SearchConfig(backend: 'hybrid'),
      );
      final writer = await fixture.open(initialize: true, hybrid: true);
      await seedCanonicalMemory(settings.workspaceDir);
      final eng = DomainLabels.parse(['eng'], field: 'domains');
      await EvidenceStore(writer).applyDrop(
        source: 'git:offline',
        mode: EvidenceDropMode.append,
        records: [
          for (final id in ['retained', 'repair'])
            EvidenceRecordInput(
              externalId: id,
              body: 'content $id',
              url: 'https://example.test/$id',
              author: 'Jo',
              domains: id == 'repair' ? eng : DomainLabels.parse(['ops'], field: 'domains'),
              createdAt: DateTime.utc(2026),
            ),
        ],
      );
      await writer.close();
      final observer = await fixture.observe();
      final sent = <String>[];
      Future<void> rebuild() async {
        final runner = DartclawRunner()
          ..addCommand(
            RebuildIndexCommand(
              config: settings,
              openInstallation: const InstallationOpener(),
              writeLine: (_) {},
              exitFn: (code) => fail('exit $code'),
              embeddingProviderFactory: () => CallbackEmbeddingProvider(
                embedDocuments: (texts) async {
                  sent.addAll(texts);
                  return List.filled(texts.length, const [1, 0]);
                },
              ),
            ),
          );
        await runner.run(['rebuild-index']);
      }

      await rebuild();
      expect(sent, containsAll(['content retained', 'content repair']));
      final id = const EvidenceLocator('git:offline', 'repair').toString();
      expect(await observer.execute('DELETE FROM evidence_vectors WHERE document_id=?', [id]), 1);
      sent.clear();
      await rebuild();
      expect(sent, ['content repair']);
      final vectors = PostgresVectorIndex(observer, table: VectorTable.evidenceChunks);
      final lexical = EvidenceProjection.bindLexicalSearch(
        PostgresFtsIndex(observer, table: PostgresFtsTable.evidenceChunks, language: settings.database.ftsLanguage),
      );
      expect((await vectors.list(userId: 'shared')).map((row) => row.documentId), contains(id));
      expect((await lexical('repair', limit: 5, anyLabelOf: eng)).single.id, id);
      expect(await lexical('unrelatedquery', limit: 5, anyLabelOf: eng), isEmpty);
      expect(
        (await vectors.search(
          [1, 0],
          userId: 'shared',
          modelFingerprint: const CallbackEmbeddingProvider().modelFingerprint,
          anyLabelOf: eng,
        )).single.documentId,
        id,
      );
      expect(
        await vectors.search(
          [1, 0],
          userId: 'shared',
          modelFingerprint: const CallbackEmbeddingProvider().modelFingerprint,
          anyLabelOf: DomainLabels.empty,
        ),
        isEmpty,
      );
    });
  }
  test('rebuilds all lexical corpora under verified ownership', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final english = installationConfig(fixture);
    final swedish = DartclawConfig(
      server: english.server,
      database: DatabaseConfig(url: fixture.dsn, ftsLanguage: 'swedish'),
    );
    final owner = await fixture.open(initialize: true);
    const words = 'hunden springer snabbt';
    await seedCanonicalMemory(
      english.workspaceDir,
      topics: const {
        'activity': [words],
      },
    );
    final conversations = PostgresConversations(owner, language: 'english');
    final session = await SessionService(baseDir: english.sessionsDir, conversations: conversations).createSession();
    final messages = MessageService(baseDir: english.sessionsDir, conversations: conversations);
    final message = await messages.insertMessage(sessionId: session.id, role: 'assistant', content: words);
    await messages.dispose();
    final eng = DomainLabels.parse(['eng'], field: 'domains');
    await EvidenceStore(owner).applyDrop(
      source: 'git:restore',
      mode: EvidenceDropMode.append,
      records: [
        EvidenceRecordInput(
          externalId: 'live',
          body: words,
          url: 'https://example.test/live',
          author: 'Jo',
          createdAt: DateTime.utc(2026),
          domains: eng,
        ),
      ],
    );
    final observer = await fixture.observe();
    final before = await databaseSnapshot(observer);
    expect(await offline(swedish, 'rebuild-index'), contains('serving instance owns'));
    expect(await databaseSnapshot(observer), before);
    await owner.close();
    expect(await offline(english, 'rebuild-index'), contains('Rebuilt index: 1 entries'));
    Future<List<String>> matches(PostgresFtsTable table, {String userId = 'owner'}) async => (await PostgresFtsIndex(
      observer,
      table: table,
      language: 'swedish',
    ).search('springa', userId: userId)).map((row) => row.id).toList();
    expect(await matches(PostgresFtsTable.memoryChunks), isEmpty);
    expect(await matches(PostgresFtsTable.conversationChunks), isEmpty);
    expect(await matches(PostgresFtsTable.evidenceChunks, userId: EvidenceProjection.userId), isEmpty);
    final marker = PostgresInstallation(fixture.root).marker;
    final original = await marker.readAsString();
    final other = session.id;
    await secureWriteFile(marker, other);
    expect(await PostgresInstallation(fixture.root).readIdentity(), other);
    final image = await databaseSnapshot(observer);
    expect(await offline(swedish, 'rebuild-index'), contains('exit=1'));
    expect(await databaseSnapshot(observer), image);
    await secureWriteFile(marker, original);
    final beforeLanguage = await databaseSnapshot(observer);
    final unknown = DartclawConfig(
      server: english.server,
      database: DatabaseConfig(url: fixture.dsn, ftsLanguage: 'unsupported'),
    );
    expect(await offline(unknown, 'rebuild-index'), contains('exit=1'));
    expect(await databaseSnapshot(observer), beforeLanguage);
    await observer.execute('''
      CREATE FUNCTION interrupt_projection() RETURNS trigger LANGUAGE plpgsql AS
      \$\$ BEGIN PERFORM pg_terminate_backend(pg_backend_pid()); RETURN NEW; END \$\$
    ''');
    await observer.execute(
      'CREATE TRIGGER interrupt_projection BEFORE INSERT ON evidence_chunks FOR EACH ROW EXECUTE FUNCTION interrupt_projection()',
    );
    expect(await offline(swedish, 'rebuild-index'), contains('exit=1'));
    expect(await matches(PostgresFtsTable.evidenceChunks, userId: EvidenceProjection.userId), isEmpty);
    await observer.execute('DROP TRIGGER interrupt_projection ON evidence_chunks');
    final rebuilt = await offline(swedish, 'rebuild-index');
    expect(rebuilt, contains('Rebuilt conversation index: 1 messages from 1 sessions'));
    expect(await matches(PostgresFtsTable.memoryChunks), hasLength(1));
    expect(await matches(PostgresFtsTable.conversationChunks), [
      ConversationIndexProjection.documentId(session.id, message.id),
    ]);
    expect(await matches(PostgresFtsTable.conversationChunks, userId: 'agent:other'), isEmpty);
    final locator = const EvidenceLocator('git:restore', 'live').toString();
    expect(await matches(PostgresFtsTable.evidenceChunks, userId: EvidenceProjection.userId), [locator]);
    final evidence = EvidenceStore(observer);
    expect((await evidence.recordByLocator(locator, anyLabelOf: eng))?.body, words);
    expect(await evidence.recordByLocator(locator, anyLabelOf: DomainLabels.empty), isNull);
    Future<List<Object?>> memberships() async => [
      await observer.query('SELECT locator,user_id FROM memory_chunks ORDER BY locator'),
      await observer.query('SELECT message_id,user_id FROM conversation_chunks ORDER BY message_id'),
      await observer.query('SELECT locator,domains::text AS domains FROM evidence_chunks ORDER BY locator'),
    ];
    final repaired = await memberships();
    final replacement = StorageWiring(
      config: swedish,
      eventBus: EventBus(),
      taskBackendFactory: (_) async => fixture.open(),
      embeddingProviderFactory: () => fail('Plain installation requested embeddings'),
      exitFn: (code) => fail('Unexpected exit $code'),
    );
    await replacement.wire();
    addTearDown(replacement.dispose);
    expect(await memberships(), repaired);
  });

  test('offline cleanup retires a fork copy without rebuilding vectors', () async {
    await _withInstallation((fixture, backend, settings) async {
      settings = settings.copyWith(
        sessions: SessionConfig(
          maintenanceConfig: const SessionMaintenanceConfig(pruneAfterDays: 0, maxSessions: 0, cronRetentionHours: 1),
        ),
      );
      await _prepare(settings);
      await seedCanonicalMemory(settings.workspaceDir);
      final history = PostgresConversations(backend, language: 'english');
      final sessions = SessionService(baseDir: settings.sessionsDir, conversations: history);
      final messages = MessageService(baseDir: settings.sessionsDir, conversations: history);
      final parent = await sessions.createSession();
      final fork = await sessions.createSession();
      final original = await messages.insertMessage(sessionId: parent.id, role: 'user', content: 'sharedcopyneedle');
      final copy = await messages.insertMessageWithIdentity(
        sessionId: fork.id,
        messageId: original.id,
        role: original.role,
        content: original.content,
        createdAt: original.createdAt,
      );
      await messages.dispose();
      var embeds = 0;
      EmbeddingProvider provider() => CallbackEmbeddingProvider(
        embedDocuments: (texts) async {
          embeds += texts.length;
          return [
            for (final _ in texts) [1, 0],
          ];
        },
      );
      final before = await _run(settings, json: true, embeddingProviderFactory: _vectorEnabled ? provider : null);
      expect(before.code, 0, reason: before.lines.join('\n'));
      final index = PostgresFtsIndex(backend, table: PostgresFtsTable.conversationChunks, language: 'english');
      final forkKey = ConversationIndexProjection.documentId(fork.id, copy.id);
      expect(await index.count(userId: 'owner'), 2);
      final embeddingCalls = embeds;
      // An expired route is the deletion authority for the searchable parent.
      final key = SessionKey.cronSession(jobId: 'orphan');
      final expired = parent.copyWith(type: SessionType.cron, channelKey: key, updatedAt: DateTime.utc(2001));
      await backend.execute('UPDATE sessions SET route_key=?,metadata=? WHERE id=?', [
        key,
        jsonEncode(expired.toJson()),
        parent.id,
      ]);

      final lines = <String>[];
      var exitCode = 0;
      final runner = DartclawRunner()
        ..addCommand(CleanupCommand(config: settings, writeLine: lines.add, exitFn: (code) => exitCode = code));
      await runner.run(['cleanup', '--enforce']);
      expect(exitCode, 0, reason: lines.join('\n'));

      expect(await sessions.getSession(parent.id), isNull);
      expect((await index.search('sharedcopyneedle', userId: 'owner')).map((row) => row.id), [forkKey]);
      if (_vectorEnabled) {
        final vectors = PostgresVectorIndex(backend, table: VectorTable.conversationChunks);
        expect((await vectors.list(userId: 'owner')).map((vector) => vector.documentId), [forkKey]);
      }
      expect(embeds, embeddingCalls);
      final rebuilt = await _run(settings, json: true, embeddingProviderFactory: _vectorEnabled ? provider : null);
      expect(rebuilt.code, 0, reason: rebuilt.lines.join('\n'));
      expect((await index.search('sharedcopyneedle', userId: 'owner')).map((row) => row.id), [forkKey]);
    });
  });

  test('managed PostgreSQL rebuild isolates corpora, recovers vector failures and clears empty sources', () async {
    await _withInstallation((fixture, backend, settings) async {
      final agentWorkspace = _managed(fixture.root, 'a');
      final agentDir = agentWorkspace.directory;
      settings = settings.copyWith(
        agent: AgentConfig(
          definitions: [AgentDefinition(id: 'a', description: 'A', prompt: 'A', workspace: agentWorkspace)],
        ),
      );
      await _prepare(settings);
      await seedCanonicalMemory(
        settings.workspaceDir,
        topics: {
          'preferences': ['memoryneedle likes tea'],
        },
      );
      await seedCanonicalMemory(
        agentDir,
        topics: {
          'preferences': ['agentmemoryneedle likes cocoa'],
        },
      );
      final history = PostgresConversations(backend, language: 'english');
      final sessions = SessionService(baseDir: settings.sessionsDir, conversations: history);
      final messages = MessageService(baseDir: settings.sessionsDir, conversations: history);
      final ownerSession = await sessions.createSession();
      final agentSession = await sessions.createSession(workspace: agentWorkspace);
      final removedSession = await sessions.createSession(
        workspace: AgentWorkspace.pinned(agentId: 'removed', directory: '${fixture.root.path}/removed-agent'),
      );
      await messages.insertMessage(
        sessionId: ownerSession.id,
        role: 'user',
        content: 'conversationneedle likes coffee',
      );
      await messages.insertMessage(
        sessionId: agentSession.id,
        role: 'user',
        content: 'agentconversationneedle likes cocoa',
      );
      await messages.insertMessage(
        sessionId: removedSession.id,
        role: 'user',
        content: 'removedconversationneedle remains administratively visible',
      );
      await messages.dispose();
      var embedded = 0;
      var failEmbedding = true;
      EmbeddingProvider provider() => CallbackEmbeddingProvider(
        embedDocuments: (documents) async {
          if (failEmbedding) throw const FileSystemException('model unavailable');
          embedded += documents.length;
          return [
            for (final _ in documents) [1.0, 0.0],
          ];
        },
      );

      if (_vectorEnabled) {
        final degraded = await _run(settings, json: true, embeddingProviderFactory: provider);
        expect(degraded.code, 0, reason: degraded.lines.join('\n'));
        final degradedData = jsonDecode(degraded.lines.single) as Map<String, dynamic>;
        expect(degradedData['memoryUnembeddedCount'], 1);
        expect(degradedData['conversationUnembeddedCount'], 1);
        expect(degradedData['vectorDegradedCorpora'], [
          'memory',
          'memory:agent:a',
          'conversation',
          'conversation:agent:a',
          'conversation:agent:removed',
        ]);
      } else {
        final lexical = await _run(settings, json: true);
        expect(lexical.code, 0, reason: lexical.lines.join('\n'));
      }
      expect(
        await PostgresFtsIndex(
          backend,
          table: PostgresFtsTable.memoryChunks,
          language: 'english',
        ).search('memoryneedle', userId: 'owner'),
        isNotEmpty,
      );
      final memoryIndex = PostgresFtsIndex(backend, table: PostgresFtsTable.memoryChunks, language: 'english');
      expect(await memoryIndex.search('agentmemoryneedle', userId: 'agent:a'), isNotEmpty);
      expect(await memoryIndex.search('memoryneedle', userId: 'agent:a'), isEmpty);
      expect(await memoryIndex.search('agentmemoryneedle', userId: 'owner'), isEmpty);
      expect(
        await PostgresFtsIndex(
          backend,
          table: PostgresFtsTable.conversationChunks,
          language: 'english',
        ).search('conversationneedle', userId: 'owner'),
        isNotEmpty,
      );

      if (_vectorEnabled) {
        failEmbedding = false;
        final recovered = await _run(settings, json: true, embeddingProviderFactory: provider);
        expect(recovered.code, 0);
        final recoveredData = jsonDecode(recovered.lines.single) as Map<String, dynamic>;
        expect(recoveredData['memoryUnembeddedCount'], 0);
        expect(recoveredData['conversationUnembeddedCount'], 0);
        expect(embedded, 5);
        expect(
          (await PostgresVectorIndex(backend, table: VectorTable.memoryChunks).list(userId: 'owner')),
          hasLength(1),
        );
        expect(
          (await PostgresVectorIndex(backend, table: VectorTable.memoryChunks).list(userId: 'agent:a')),
          hasLength(1),
        );
        expect(
          (await PostgresVectorIndex(backend, table: VectorTable.conversationChunks).list(userId: 'owner')),
          hasLength(1),
        );
        expect(
          (await PostgresVectorIndex(backend, table: VectorTable.conversationChunks).list(userId: 'agent:a')),
          hasLength(1),
        );
        expect(
          (await PostgresVectorIndex(backend, table: VectorTable.conversationChunks).list(userId: 'agent:removed')),
          hasLength(1),
        );
        expect(
          await PostgresVectorIndex(backend, table: VectorTable.memoryChunks).list(userId: 'agent:removed'),
          isEmpty,
        );
        expect((await _run(settings, json: true, embeddingProviderFactory: provider)).code, 0);
        expect(embedded, 5, reason: 'a second lexical publication must reuse matching vector rows');
      }

      await seedCanonicalMemory(settings.workspaceDir);
      await backend.execute('DELETE FROM messages');
      final cleared = await _run(settings, json: true, embeddingProviderFactory: _vectorEnabled ? provider : null);
      expect(cleared.code, 0);
      expect(await memoryIndex.search('memoryneedle', userId: 'owner'), isEmpty);
      expect(await memoryIndex.search('agentmemoryneedle', userId: 'agent:a'), isNotEmpty);
      if (_vectorEnabled) {
        expect(await PostgresVectorIndex(backend, table: VectorTable.memoryChunks).list(userId: 'owner'), isEmpty);
        expect(
          await PostgresVectorIndex(backend, table: VectorTable.memoryChunks).list(userId: 'agent:a'),
          hasLength(1),
        );
        expect(
          await PostgresVectorIndex(backend, table: VectorTable.conversationChunks).list(userId: 'owner'),
          isEmpty,
        );
        expect(
          await PostgresVectorIndex(backend, table: VectorTable.conversationChunks).list(userId: 'agent:a'),
          isEmpty,
        );
        expect(
          await PostgresVectorIndex(backend, table: VectorTable.conversationChunks).list(userId: 'agent:removed'),
          isEmpty,
        );
      }
      expect(_databaseFiles(fixture.root), isEmpty);
    });
  });

  test('one invalid configured workspace does not replace healthy owner or sibling rows', () async {
    await _withInstallation((fixture, backend, settings) async {
      final agentA = _managed(fixture.root, 'a');
      final agentB = _managed(fixture.root, 'b');
      final agentADir = agentA.directory;
      final agentBDir = agentB.directory;
      settings = settings.copyWith(
        agent: AgentConfig(
          definitions: [
            AgentDefinition(id: 'a', description: 'A', prompt: 'A', workspace: agentA),
            AgentDefinition(id: 'b', description: 'B', prompt: 'B', workspace: agentB),
          ],
        ),
      );
      await _prepare(settings);
      await seedCanonicalMemory(
        settings.workspaceDir,
        topics: const {
          'general': ['owner-postgres-marker'],
        },
      );
      await seedCanonicalMemory(
        agentADir,
        topics: const {
          'general': ['agent-a-postgres-marker'],
        },
      );
      File('$agentBDir/MEMORY.md')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('## general\n- invalid preview row\n');

      final result = await _run(settings);
      final index = PostgresFtsIndex(backend, table: PostgresFtsTable.memoryChunks, language: 'english');

      expect(result.code, 1);
      expect(result.lines, contains(allOf(contains('agent:b'), contains('preflight failed'))));
      expect((await index.search('owner-postgres-marker', userId: 'owner')).single.chunk, 'owner-postgres-marker');
      expect(
        (await index.search('agent-a-postgres-marker', userId: 'agent:a')).single.chunk,
        'agent-a-postgres-marker',
      );
      expect(await index.search('owner-postgres-marker', userId: 'agent:a'), isEmpty);
      expect(await index.search('agent-a-postgres-marker', userId: 'owner'), isEmpty);
      expect(await index.search('invalid', userId: 'agent:b'), isEmpty);
    });
  });

  test('transactional rebuild retains prior rows on every pre-publication failure', () async {
    await _withInstallation((fixture, backend, settings) async {
      await seedCanonicalMemory(
        settings.workspaceDir,
        topics: const {
          'snapshots': ['snapshot alpha', 'snapshot beta', 'snapshot gamma'],
        },
      );
      final initial = await _run(settings);
      expect(initial.code, 0);
      expect(initial.lines[2], 'Rebuilt index: 3 entries at collection revision 2; health=healthy');
      expect(initial.lines, contains('Rebuilt conversation index: 0 messages from 0 sessions'));
      final index = PostgresFtsIndex(backend, table: PostgresFtsTable.memoryChunks, language: 'english');
      await seedCanonicalMemory(
        settings.workspaceDir,
        topics: const {
          'snapshots': ['snapshot alpha', 'snapshot beta', 'snapshot gamma', 'snapshot delta'],
        },
      );
      final corpus = MemoryCorpusService(workspaceDir: settings.workspaceDir);
      final manifest = await corpus.manifest();
      await corpus.close();
      final health = IndexHealthStore(workspaceDir: settings.workspaceDir);
      for (final stage in [
        IndexReconcileTransition.populated,
        IndexReconcileTransition.validated,
        IndexReconcileTransition.beforeSwap,
      ]) {
        final result = await _run(
          settings,
          reconciler: CanonicalIndexReconciler(
            healthStore: health,
            target: TransactionalRebuildTarget(
              backend,
              indexFactory: (tx) =>
                  PostgresFtsIndex.withinTransaction(tx, table: PostgresFtsTable.memoryChunks, language: 'english'),
            ),
            transitionHook: (transition) async {
              if (transition == stage) throw StateError('injected publication failure');
            },
          ),
        );
        expect(result.code, 1, reason: stage.name);
        expect(
          (await index.search('snapshot', userId: 'owner')).map((hit) => hit.chunk),
          unorderedEquals(['snapshot alpha', 'snapshot beta', 'snapshot gamma']),
        );
        final evidence = await health.read(
          canonicalRevision: manifest.collectionRevision,
          canonicalFingerprint: manifest.fingerprint,
        );
        expect(evidence.state, IndexHealthState.degraded);
        expect(evidence.failureStage, switch (stage) {
          IndexReconcileTransition.populated => 'populate',
          IndexReconcileTransition.validated => 'validate',
          IndexReconcileTransition.beforeSwap => 'swap',
          _ => throw StateError('Uncovered failure stage'),
        });
      }
      final result = await _run(settings);
      expect(result.code, 0);
      expect(
        result.lines[2],
        'Rebuilt index: 4 entries at collection revision ${manifest.collectionRevision}; health=healthy',
      );
      expect(
        (await index.search('snapshot', userId: 'owner')).map((hit) => hit.chunk),
        unorderedEquals(['snapshot alpha', 'snapshot beta', 'snapshot gamma', 'snapshot delta']),
      );
      final evidence = await health.read(
        canonicalRevision: manifest.collectionRevision,
        canonicalFingerprint: manifest.fingerprint,
      );
      expect(evidence.isCurrent(manifest.collectionRevision, manifest.fingerprint), isTrue);
      expect(_databaseFiles(fixture.root), isEmpty);
      final json = await _run(settings, json: true);
      expect(json.code, 0);
      expect(jsonDecode(json.lines.single), {
        'canonicalRevision': manifest.collectionRevision,
        'indexedRows': 4,
        'health': 'healthy',
        'reconciled': false,
        'conversationMessages': 0,
        'conversationSessions': 0,
        if (_vectorEnabled) ...{'memoryUnembeddedCount': 0, 'conversationUnembeddedCount': 0},
      });
    });
  });

  test('unknown language refuses without writing index health evidence', () async {
    await _withInstallation((fixture, _, english) async {
      final settings = _language(english, 'klingon');
      final result = await _run(settings);
      expect(result.code, 1);
      for (final expected in ['database.fts_language', 'klingon', 'english', 'swedish']) {
        expect(result.lines.last, contains(expected));
      }
      expect(result.lines.join('\n').contains(fixture.dsn), isFalse);
      expect(File(IndexHealthStore(workspaceDir: settings.workspaceDir).path).existsSync(), isFalse);
      expect(_databaseFiles(fixture.root), isEmpty);
    });
  });

  test('rebuild applies a changed language to memory and conversation search', () async {
    await _withInstallation((fixture, backend, settings) async {
      final english = settings;
      await seedCanonicalMemory(
        english.workspaceDir,
        topics: const {
          'activity': ['hunden springer snabbt'],
        },
      );
      final history = PostgresConversations(backend, language: 'english');
      final sessions = SessionService(baseDir: english.sessionsDir, conversations: history);
      final messages = MessageService(baseDir: english.sessionsDir, conversations: history);
      final session = await sessions.createSession();
      await messages.insertMessage(sessionId: session.id, role: 'assistant', content: 'hunden springer snabbt');
      await messages.dispose();
      expect((await _run(english)).code, 0);
      final swedishIndex = PostgresFtsIndex(backend, table: PostgresFtsTable.memoryChunks, language: 'swedish');
      final swedishConversation = PostgresFtsIndex(
        backend,
        table: PostgresFtsTable.conversationChunks,
        language: 'swedish',
      );
      expect(await swedishIndex.search('springa', userId: 'owner'), isEmpty);
      expect(await swedishConversation.search('springa', userId: 'owner'), isEmpty);
      final result = await _run(_language(english, 'swedish'));
      expect(result.code, 0);
      expect(result.lines[2], 'Rebuilt index: 1 entries at collection revision 2; health=healthy');
      expect(result.lines, contains('Rebuilt conversation index: 1 messages from 1 sessions'));
      expect((await swedishIndex.search('springa', userId: 'owner')).map((hit) => hit.chunk), [
        'hunden springer snabbt',
      ]);
      expect((await swedishConversation.search('springa', userId: 'owner')).map((hit) => hit.chunk), [
        'hunden springer snabbt',
      ]);
      expect(_databaseFiles(fixture.root), isEmpty);
    });
  });
}

/// Runs [body] on an initialized installation that the commands open themselves; its backend only observes.
Future<void> _withInstallation(
  Future<void> Function(TestPostgresInstallation fixture, PostgresBackend backend, DartclawConfig settings) body,
) async {
  final fixture = await TestPostgresInstallation.create(addTearDown, hybrid: _vectorEnabled);
  await (await fixture.open(initialize: true, hybrid: _vectorEnabled)).close();
  await body(
    fixture,
    await fixture.observe(),
    DartclawConfig(
      server: ServerConfig(dataDir: fixture.root.path),
      database: DatabaseConfig(url: fixture.dsn, ftsLanguage: 'english'),
      search: SearchConfig(backend: _vectorEnabled ? 'hybrid' : 'lexical'),
    ),
  );
}

DartclawConfig _language(DartclawConfig config, String language) => config.copyWith(
  database: DatabaseConfig(url: config.database.url, ftsLanguage: language),
);

AgentWorkspace _managed(Directory root, String id) =>
    AgentWorkspace.managed(agentId: id, dataDir: root.path, ownerWorkspaceDir: p.join(root.path, 'workspace'));

bool get _vectorEnabled => Platform.environment['DARTCLAW_TEST_SEARCH_BACKEND'] == 'hybrid';

Future<void> _prepare(DartclawConfig config) =>
    WorkspaceService(dataDir: config.server.dataDir)
        .prepareManagedAgents(config.agent.definitions.map((definition) => definition.workspace!).toList());

Future<({int code, List<String> lines})> _run(
  DartclawConfig config, {
  CanonicalIndexReconciler? reconciler,
  EmbeddingProvider Function()? embeddingProviderFactory,
  bool json = false,
}) async {
  final lines = <String>[];
  var code = 0;
  final runner = DartclawRunner()
    ..addCommand(
      RebuildIndexCommand(
        config: config,
        writeLine: lines.add,
        exitFn: (value) => code = value,
        indexReconciler: reconciler,
        embeddingProviderFactory: embeddingProviderFactory ?? (_vectorEnabled ? CallbackEmbeddingProvider.new : null),
      ),
    );
  await runner.run(['rebuild-index', if (json) '--json']);
  return (code: code, lines: lines);
}

List<String> _databaseFiles(Directory directory) => directory
    .listSync(recursive: true)
    .whereType<File>()
    .map((file) => file.path)
    .where((path) => path.contains('.db') || path.contains('.dartclaw-rebuild-'))
    .toList();
