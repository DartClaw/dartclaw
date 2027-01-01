@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/testing.dart' show FakeProviderAuthPreflight;
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';

import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart' show McpCaller, McpCallerIdentity;

const _configuredDsn = 'postgresql://runtime:RuntimeSearchSecretX9@injected.invalid/dartclaw';

void main() {
  test('repairs approved memory after projection failure', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final workspace = AgentWorkspace.managed(
      agentId: 'lab',
      dataDir: fixture.root.path,
      ownerWorkspaceDir: '${fixture.root.path}/workspace',
    );
    final config = _config(
      fixture.root,
      fixture.dsn,
      agents: [
        AgentDefinition(
          id: 'lab',
          description: 'Lab',
          prompt: 'Lab',
          workspace: workspace,
          allowedTools: const {'memory_apply', 'memory_read', 'memory_search', 'memory_observe'},
        ),
      ],
    );
    await (await fixture.open(initialize: true)).close();
    await WorkspaceService(dataDir: fixture.root.path).prepareManagedAgents([workspace]);
    await seedCanonicalMemory(
      workspace.directory,
      topics: const {
        'research': ['The obsoleteword document stays in the worktree.', 'A companion approved entry.'],
      },
    );
    await seedCanonicalMemory(config.workspaceDir);
    Future<DartclawRuntime> boot() async {
      final writer = await fixture.open();
      return DartclawRuntime.build(
        config,
        dataDir: fixture.root.path,
        port: 0,
        harnessFactory: _harnessFactory(),
        taskBackendFactory: (_) async => writer,
        stderrLine: (_) {},
        exitFn: _unexpectedExit,
        resolvedConfigPath: '${fixture.root.path}/dartclaw.yaml',
        messageRedactor: MessageRedactor(),
        resolvedAssets: const ResolvedAssets.embedded(),
        providerAuthPreflight: FakeProviderAuthPreflight(),
      );
    }

    final first = await boot();
    final observer = await fixture.observe();
    final session = await first.sessionService.createSession(workspace: workspace);
    final corpus = MemoryCorpusService(workspaceDir: workspace.directory);
    addTearDown(corpus.close);
    final revision = (await corpus.manifest()).collectionRevision;
    final caller = McpCaller(
      identity: () => McpCallerIdentity(authorityId: 'agent:lab', sessionId: session.id, agentId: 'lab'),
    );
    try {
      final original = await _callTool(first.server!, 'memory_search', {'query': 'obsoleteword'}, caller: caller);
      expect(original['results'], hasLength(1));
      final row = (await observer.query(
        "SELECT entry_id,entry_revision FROM memory_chunks WHERE text LIKE '%obsoleteword%'",
      )).single;
      await observer.execute(
        "ALTER TABLE memory_chunks ADD CONSTRAINT reject_edit CHECK (text NOT LIKE '%auroralmarker%')",
      );
      final saved = await _callTool(first.server!, 'memory_apply', {
        'expectedRevision': revision,
        'operations': [
          {
            'kind': 'revise',
            'targetId': row['entry_id'],
            'expectedEntryRevision': row['entry_revision'],
            'state': 'active',
            'correlationId': 'approved-edit',
            'topic': 'research',
            'content': 'The auroralmarker document stays in the worktree.',
          },
        ],
      }, caller: caller);
      expect(saved['canonicalOutcome'], 'committed');
      expect(saved['indexOutcome'], 'degraded');
      expect(await observer.query("SELECT locator FROM memory_chunks WHERE text LIKE '%auroralmarker%'"), isEmpty);

      final documents = MemoryIndexProjection.documents(
        await corpus.readCorpus(),
        principal: workspace.storagePrincipal,
      );
      expect(documents.expand((entry) => entry.chunks), contains(contains('auroralmarker')));
      expect((await corpus.manifest()).collectionRevision, saved['collectionRevision']);

      expect(saved['collectionRevision'], revision + 1);
      expect(documents.expand((entry) => entry.chunks), isNot(contains(contains('obsoleteword'))));
      expect(await observer.query("SELECT locator FROM memory_chunks WHERE text LIKE '%obsoleteword%'"), hasLength(1));
      final searched = await _callTool(first.server!, 'memory_search', {'query': 'obsoleteword'}, caller: caller);
      expect(searched['results'], isEmpty);
      expect(searched['degradedLayers'], contains('memory'));
    } finally {
      await first.shutdown();
    }
    await observer.execute('ALTER TABLE memory_chunks DROP CONSTRAINT reject_edit');
    final restarted = await boot();
    try {
      final searched = await _callTool(restarted.server!, 'memory_search', {'query': 'auroralmarker'}, caller: caller);
      expect(
        (await _callTool(restarted.server!, 'memory_search', {'query': 'obsoleteword'}, caller: caller))['results'],
        isEmpty,
      );
      expect((await corpus.manifest()).collectionRevision, revision + 1);
      expect((await _callTool(restarted.server!, 'memory_search', {'query': 'auroralmarker'}))['results'], isEmpty);
      expect((searched['results'] as List).single, containsPair('snippet', contains('auroralmarker')));
      expect(await observer.query("SELECT locator FROM memory_chunks WHERE text LIKE '%obsoleteword%'"), isEmpty);
      expect(await observer.query("SELECT user_id FROM memory_chunks WHERE text LIKE '%auroralmarker%'"), [
        {'user_id': workspace.storagePrincipal},
      ]);
    } finally {
      await restarted.shutdown();
    }
  });

  test('repairs live originals and retires only the affected lifetime', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final config = _config(fixture.root, fixture.dsn);
    Future<StorageWiring> start({bool initialize = false}) async {
      final owner = await fixture.open(initialize: initialize);
      if (initialize) {
        await seedCanonicalMemory(
          config.workspaceDir,
          topics: const {
            'research': ['Current keywords.'],
          },
        );
      }
      final storage = StorageWiring(
        config: config,
        eventBus: EventBus(),
        taskBackendFactory: (_) async => owner,
        embeddingProviderFactory: () => fail('lexical requested embeddings'),
        exitFn: _unexpectedExit,
      );
      await storage.wire();
      addTearDown(storage.dispose);
      return storage;
    }

    final original = await start(initialize: true);
    final observer = await fixture.observe();
    final rows = <Map<String, Object?>>[];
    final tracked = RecordingDatabaseBackend(original.hostedTaskBackend!, onRows: rows.addAll);
    final sessions = SessionService(
      baseDir: config.sessionsDir,
      conversations: PostgresConversations(tracked, language: config.database.ftsLanguage),
    );
    final parent = await sessions.createSession();
    final branch = parent.copyWith(id: '00000000-0000-4000-8000-000000000033');
    final sibling = await sessions.createSession();
    final turns = original.messages;
    final admitted = await turns.insertMessage(sessionId: parent.id, role: 'user', content: 'forkcrystal');
    await turns.insertMessage(sessionId: parent.id, role: 'assistant', content: 'parentonly');
    await sessions.updateConversationState(parent.id, await sessions.getConversationState(parent.id));
    await turns.conversations!.branch(
      destination: branch,
      link: ConversationBranchLink(
        mutationId: 'fork',
        kind: ConversationBranchKind.fork,
        sourceSessionId: parent.id,
        sourceMessageId: admitted.id,
        destinationSessionId: branch.id,
        destinationMessageId: admitted.id,
        createdAt: DateTime.timestamp(),
      ),
      source: await sessions.getConversationState(parent.id),
      child: ConversationState(),
      copies: [admitted],
      files: const {},
      editedMetadata: null,
    );
    final child = (await turns.getMessage(branch.id, admitted.id))!;
    final extra = await turns.insertMessage(sessionId: sibling.id, role: 'user', content: 'siblingmarker');
    for (final session in [
      await sessions.createSession(type: SessionType.task),
      await sessions.createSession(type: SessionType.cron),
      await sessions.createSession(retention: ConversationRetention.process),
    ]) {
      await MessageService(
        baseDir: config.sessionsDir,
        conversations: turns.conversations,
        retentionForSession: sessions.retentionFor,
      ).insertMessage(sessionId: session.id, role: 'user', content: 'forbiddenmarker');
    }
    final branchId = ConversationIndexProjection.documentId(branch.id, child.id);
    expect(await observer.query("SELECT message_id FROM conversation_chunks WHERE text='forkcrystal'"), hasLength(2));
    rows.clear();
    await sessions.clearCurrentLifetime(
      parent.id,
      await sessions.getConversationState(parent.id),
      DateTime.timestamp(),
    );
    expect(rows.expand((row) => row.keys), isNot(contains(anyOf('content', 'text', 'content_tsv'))));
    expect(rows.toString(), isNot(contains(extra.content)));
    expect(await observer.query("SELECT message_id FROM conversation_chunks WHERE text='forkcrystal'"), [
      {'message_id': branchId},
    ]);
    final evidence = [
      for (final id in ['live', 'removed'])
        EvidenceRecordInput(
          externalId: id,
          body: '${id}first ${'word ' * 97}\n\n${id}second',
          url: 'https://example.test/$id',
          author: 'Jo',
          createdAt: DateTime.utc(2026),
          domains: DomainLabels.parse(['eng'], field: 'domains'),
        ),
    ];
    Future<EvidenceDropResult> drop(List<EvidenceRecordInput> records) =>
        original.evidence.applyDrop(source: 'git:restore', mode: EvidenceDropMode.snapshot, records: records);
    await drop(evidence);
    expect(await observer.query('SELECT locator FROM evidence_chunks'), hasLength(4));
    await observer.execute("DELETE FROM evidence_chunks WHERE chunk_index=1 AND locator LIKE '%live'");
    expect((await drop([evidence.first])).unchanged, 1);
    expect(await observer.query('SELECT locator FROM evidence_chunks'), hasLength(1));
    expect(await observer.execute('DELETE FROM conversation_chunks WHERE message_id=?', [branchId]), 1);
    await original.dispose();
    expect(await observer.execute("UPDATE memory_chunks SET content_tsv=to_tsvector('english','wronglanguage')"), 1);
    final restored = await start();
    expect(
      await observer.query(
        "SELECT locator FROM memory_chunks WHERE content_tsv IS DISTINCT FROM to_tsvector('english',text)",
      ),
      isEmpty,
    );
    expect((await restored.conversationSearch.search('forkcrystal')).single.documentId, branchId);
    expect((await restored.messages.getMessage(branch.id, child.id))?.content, child.content);
    expect(await restored.conversationIndex.search('forkcrystal', userId: 'agent:other'), isEmpty);
    expect(
      (await restored.conversationSearch.searchOriginals(
        'forkcrystal',
        principal: 'owner',
        documentIds: {ConversationIndexProjection.documentId(sibling.id, child.id)},
        limit: 10,
      )).hits,
      isEmpty,
    );
    expect(await restored.conversationSearch.search('parentonly OR forbiddenmarker'), isEmpty);
    expect(await observer.query('SELECT message_id FROM conversation_chunks'), hasLength(2));
    final visible = DomainLabels.parse(['eng'], field: 'domains');
    final hits = await restored.evidenceSearch('livesecond', limit: 5, anyLabelOf: visible);
    final locator = EvidenceLocator('git:restore', 'live').toString();
    expect(hits.single.id, locator);
    expect((await restored.evidence.recordByLocator(locator, anyLabelOf: visible))?.body, evidence.first.body);
    expect(await restored.evidenceSearch('livesecond', limit: 5, anyLabelOf: DomainLabels.empty), isEmpty);
    expect(await restored.evidenceSearch('removedfirst', limit: 5), isEmpty);
    expect(await restored.evidence.recordByLocator(const EvidenceLocator('git:restore', 'removed').toString()), isNull);
  });
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);
  test('unknown PostgreSQL language aborts before search services are composed', () async {
    await withPostgresBackend((backend, _) async {
      final dataDir = Directory.systemTemp.createTempSync('postgres_runtime_language_');
      final config = _config(dataDir, _configuredDsn, ftsLanguage: 'klingon');
      await seedCanonicalMemory(config.workspaceDir);
      final configFile = File('${dataDir.path}/dartclaw.yaml')..writeAsStringSync('# test\n');
      final records = <LogRecord>[];
      final previousLevel = Logger.root.level;
      Logger.root.level = Level.ALL;
      final subscription = Logger.root.onRecord.listen(records.add);
      var taskOpens = 0;
      var serverCompositions = 0;
      Object? error;
      DartclawRuntime? runtime;
      try {
        runtime = await DartclawRuntime.build(
          config,
          dataDir: dataDir.path,
          port: 0,
          harnessFactory: _harnessFactory(),
          taskBackendFactory: (_) async {
            taskOpens++;
            return backend;
          },
          serverFactory: (server) {
            serverCompositions++;
            return server;
          },
          stderrLine: (_) {},
          exitFn: (code) => throw _RuntimeExit(code),
          resolvedConfigPath: configFile.path,
          messageRedactor: MessageRedactor(),
          resolvedAssets: const ResolvedAssets.embedded(),
          providerAuthPreflight: FakeProviderAuthPreflight(),
        );
        error = StateError('Expected runtime startup to fail');
      } catch (caught) {
        error = caught;
      } finally {
        await runtime?.shutdown();
        await subscription.cancel();
        Logger.root.level = previousLevel;
      }

      final observable = [
        '$error',
        for (final record in records) '${record.message}\n${record.error ?? ''}',
      ].join('\n');
      expect(error, isA<_RuntimeExit>().having((value) => value.code, 'code', 1));
      expect(taskOpens, 1);
      expect(serverCompositions, 0);
      expect(observable, contains('database.fts_language'));
      expect(observable, contains('klingon'));
      expect(observable, contains('english'));
      expect(observable, contains('swedish'));
      expect(observable, isNot(contains(_configuredDsn)));
      final userInfo = Uri.parse(_configuredDsn).userInfo;
      if (userInfo.isNotEmpty) expect(observable, isNot(contains(userInfo)));
      _expectNoDatabaseFiles(dataDir);
      dataDir.deleteSync(recursive: true);
    });
  });

  test('post-commit memory projection feeds search status and the Knowledge Hub', () async {
    await withPostgresBackend((backend, _) async {
      final dataDir = Directory.systemTemp.createTempSync('postgres_runtime_search_');
      final config = _config(dataDir, _configuredDsn);
      await seedCanonicalMemory(config.workspaceDir);
      final configFile = File('${dataDir.path}/dartclaw.yaml')..writeAsStringSync('# test\n');
      DartclawRuntime? runtime;
      try {
        runtime = await DartclawRuntime.build(
          config,
          dataDir: dataDir.path,
          port: 0,
          harnessFactory: _harnessFactory(),
          taskBackendFactory: (_) async => backend,
          stderrLine: (_) {},
          exitFn: _unexpectedExit,
          resolvedConfigPath: configFile.path,
          messageRedactor: MessageRedactor(),
          resolvedAssets: const ResolvedAssets.embedded(),
          providerAuthPreflight: FakeProviderAuthPreflight(),
        );

        const memoryText = 'The celestialdurability protocol survives every restart.';
        final observed = await _callTool(runtime.server!, 'memory_observe', {
          'text': memoryText,
          'role': 'observation',
        });
        expect(observed, containsPair('indexState', 'current'));

        final searched = await _callTool(runtime.server!, 'memory_search', {'query': 'celestialdurability'});
        final results = searched['results'] as List<dynamic>;
        expect(results, hasLength(1));
        expect((results.single as Map<String, dynamic>)['snippet'], contains(memoryText));

        final memoryPage = await runtime.server!.handler(Request('GET', Uri.parse('http://localhost/memory')));
        expect(memoryPage.statusCode, 200);
        expect(await memoryPage.readAsString(), contains('1</span> <span class="metric-sub-inline">rebuildable rows'));

        final knowledgeResponse = await runtime.server!.handler(
          Request('GET', Uri.parse('http://localhost/knowledge?q=celestialdurability&layer=memory')),
        );
        final knowledgeHtml = await knowledgeResponse.readAsString();
        expect(knowledgeResponse.statusCode, 200);
        expect(knowledgeHtml, contains(memoryText));
        expect(knowledgeHtml, contains('layer-badge--memory'));
        _expectNoDatabaseFiles(dataDir);
      } finally {
        await runtime?.shutdown();
        if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
      }
    });
  });

  test('failed PostgreSQL reconciliation retains prior rows without serving stale memory', () async {
    await withPostgresBackend((backend, _) async {
      final dataDir = Directory.systemTemp.createTempSync('postgres_runtime_reconcile_');
      final config = _config(dataDir, _configuredDsn);
      await seedCanonicalMemory(
        config.workspaceDir,
        topics: const {
          'replacement': ['A replacement corpus row that must not publish after the injected failure.'],
        },
      );
      await validatePostgresFtsLanguage(backend, config.database.ftsLanguage);
      final persistentIndex = PostgresFtsIndex(
        backend,
        table: PostgresFtsTable.memoryChunks,
        language: config.database.ftsLanguage,
      );
      await persistentIndex.upsert([
        SearchDocument(
          id: 'prior-persistent-row',
          chunks: const ['The prior celestialdurability record remains searchable.'],
          metadata: const {
            'source': 'memory/prior.md',
            'role': 'observation',
            'provenance': 'runtime-live-fixture',
            'entry_id': 'prior-persistent-row',
            'entry_revision': '1',
          },
          timestamp: DateTime.utc(2026, 9, 9),
        ),
      ], userId: 'owner');
      await backend.execute('''
        CREATE FUNCTION reject_runtime_memory_rebuild() RETURNS trigger
        LANGUAGE plpgsql AS \$function\$
        BEGIN
          RAISE EXCEPTION 'injected memory rebuild failure' USING ERRCODE = 'P0001';
        END
        \$function\$
      ''');
      await backend.execute('''
        CREATE TRIGGER reject_runtime_memory_rebuild
        BEFORE INSERT ON memory_chunks
        FOR EACH ROW EXECUTE FUNCTION reject_runtime_memory_rebuild()
      ''');

      final configFile = File('${dataDir.path}/dartclaw.yaml')..writeAsStringSync('# test\n');
      DartclawRuntime? runtime;
      try {
        runtime = await DartclawRuntime.build(
          config,
          dataDir: dataDir.path,
          port: 0,
          harnessFactory: _harnessFactory(),
          taskBackendFactory: (_) async => backend,
          stderrLine: (_) {},
          exitFn: _unexpectedExit,
          resolvedConfigPath: configFile.path,
          messageRedactor: MessageRedactor(),
          resolvedAssets: const ResolvedAssets.embedded(),
          providerAuthPreflight: FakeProviderAuthPreflight(),
        );

        final priorRows = await persistentIndex.search('celestialdurability', userId: 'owner');
        expect(priorRows.map((row) => row.id), ['prior-persistent-row']);
        expect(priorRows.single.chunk, contains('prior celestialdurability record'));
        final searched = await _callTool(runtime.server!, 'memory_search', {'query': 'celestialdurability'});
        expect(searched['results'], isEmpty);
        expect(searched['degradedLayers'], contains('memory'));
        expect(searched['degradations'], contains(containsPair('reason', 'indexNotCurrent')));

        final memoryPage = await runtime.server!.handler(Request('GET', Uri.parse('http://localhost/memory')));
        expect(memoryPage.statusCode, 200);
        expect(
          await memoryPage.readAsString(),
          contains(RegExp('status-badge-warning">\\s*degraded<', caseSensitive: false)),
        );
        _expectNoDatabaseFiles(dataDir);
      } finally {
        await runtime?.shutdown();
        if (dataDir.existsSync()) dataDir.deleteSync(recursive: true);
      }
    });
  });
}

Future<Map<String, dynamic>> _callTool(
  DartclawServer server,
  String name,
  Map<String, dynamic> arguments, {
  McpCaller? caller,
}) async {
  final protocol = caller == null ? server.mcpHandler : server.mcpHandler.forCaller(caller);
  final raw = await protocol.handleRequest(
    jsonEncode({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'tools/call',
      'params': {'name': name, 'arguments': arguments},
    }),
  );
  final response = jsonDecode(raw!) as Map<String, dynamic>;
  expect(response['error'], isNull);
  final result = response['result'] as Map<String, dynamic>;
  expect(result['isError'], isNot(true));
  final content = (result['content'] as List<dynamic>).single as Map<String, dynamic>;
  return jsonDecode(content['text'] as String) as Map<String, dynamic>;
}

HarnessFactory _harnessFactory() => HarnessFactory()..register('claude', (_) => FakeAgentHarness());

DartclawConfig _config(
  Directory dataDir,
  String dsn, {
  String ftsLanguage = 'english',
  List<AgentDefinition> agents = const [],
}) => DartclawConfig(
  agent: AgentConfig(provider: 'claude', definitions: agents),
  credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
  providers: ProvidersConfig(entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)}),
  gateway: const GatewayConfig(authMode: 'none'),
  database: DatabaseConfig(
    url: dsn,
    urlEnvVars: const ['DARTCLAW_TEST_POSTGRES_URL'],
    poolSize: 3,
    ftsLanguage: ftsLanguage,
  ),
  server: ServerConfig(dataDir: dataDir.path, claudeExecutable: Platform.resolvedExecutable),
);

void _expectNoDatabaseFiles(Directory dataDir) {
  final artifacts = dataDir
      .listSync(recursive: true, followLinks: false)
      .where((entity) {
        final name = entity.uri.pathSegments.where((segment) => segment.isNotEmpty).last;
        return name.contains('.db') || name.contains('dartclaw-rebuild') || name.endsWith('.previous');
      })
      .map((entity) => entity.path)
      .toList(growable: false);
  expect(artifacts, isEmpty);
}

Never _unexpectedExit(int code) {
  throw StateError('Unexpected exit($code) during PostgreSQL runtime search test');
}

final class _RuntimeExit implements Exception {
  const new(this.code);

  final int code;
}
