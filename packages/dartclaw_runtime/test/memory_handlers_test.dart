import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart' show McpCallerContext, mcpStewardPrincipal;
import 'package:dartclaw_runtime/src/memory_handlers.dart'
    show MemoryReadContext, maxMemoryCaptureTextLength, maxMemoryReadResponseBytes;
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show InMemoryTemporalKnowledgeGraphService, openPreparedTaskBackend;
import 'package:test/test.dart';

import 'helpers/search_index_test_support.dart';

import 'package:uuid/uuid.dart';

const _captureContext = MemoryCaptureContext(
  originKind: MemoryOriginKind.turn,
  sourceLocator: 'session:alpha',
  sourceEvent: 'message:1',
  caller: 'memory_observe',
  sessionRef: 'alpha',
  audiencePrincipal: 'owner',
);

const _gatewayContext = MemoryCaptureContext(
  sourceLocator: 'tool:memory_observe',
  caller: 'mcp-gateway:memory_observe',
);

Map<String, dynamic> _json(Map<String, dynamic> result) {
  final content = result['content'] as List<dynamic>;
  return jsonDecode((content.single as Map<String, dynamic>)['text'] as String) as Map<String, dynamic>;
}

Future<Map<String, dynamic>> _add(
  MemoryHandlers handlers,
  MemoryCorpusService corpus,
  String content,
  String topic,
) async {
  final revision = (await corpus.readCorpus()).index.metadata.revision;
  final response = _json(
    await handlers.apply({
      'expectedRevision': revision,
      'operations': [
        {'kind': 'add', 'correlationId': 'add-$revision', 'topic': topic, 'content': content},
      ],
    }, _captureContext),
  );
  final operations = response['operations'] as Map<String, dynamic>;
  return operations.values.single as Map<String, dynamic>;
}

void main() {
  late DatabaseBackend taskBackend;
  late FullTextIndex memory;
  late MemoryCorpusService corpus;
  late MemoryFileService memoryFile;
  late Directory workspace;
  late SearchBackend search;
  late MemoryHandlers handlers;
  late MemoryReadContext ownerRead;
  late KnowledgeReadAuthority authority;

  setUp(() async {
    taskBackend = await openPreparedTaskBackend();
    memory = await prepareMemoryIndex();
    workspace = Directory.systemTemp.createTempSync('memory_handlers_test_');
    corpus = MemoryCorpusService(workspaceDir: workspace.path);
    memoryFile = MemoryFileService(baseDir: workspace.path, corpusService: corpus);
    final wiki = WikiSearchSource(workspaceDir: workspace.path);
    authority = KnowledgeReadAuthority(
      kg: InMemoryTemporalKnowledgeGraphService(),
      mcpClients: const [],
      wiki: wiki,
      inbox: KnowledgeInboxReadService(workspaceDir: workspace.path),
      allowlistRows: GroupConfigResolver.fromChannelEntries({
        ChannelType.slack: [
          GroupEntry(
            id: 'C0ENG',
            domains: DomainLabels.parse(['eng'], field: 'domains'),
          ),
        ],
      }),
    );
    ownerRead = (
      userId: 'owner',
      caller: const McpCallerContext(authorityId: mcpStewardPrincipal, sourceEvent: 'test'),
      authority: authority,
    );
    search = ComposedSearchBackend(
      personal: LexicalSearchBackend(index: memory),
      wiki: wiki,
    );
    handlers = createMemoryHandlers(
      memoryIndex: memory,
      memoryFile: memoryFile,
      corpusService: corpus,
      searchBackend: search,
      nativeSourceResolver: const LiveMemorySourceResolver(),
      now: () => DateTime.utc(2026, 8, 12, 10),
    );
  });

  tearDown(() async {
    await corpus.close();
    await taskBackend.close();
    workspace.deleteSync(recursive: true);
  });

  test('observation capture returns canonical identity and advances the shared revision', () async {
    final base = await corpus.manifest();
    await IndexHealthStore(workspaceDir: workspace.path)
        .recordHealthy(canonicalRevision: base.collectionRevision, canonicalFingerprint: base.fingerprint);
    final before = base.collectionRevision;

    final response = _json(
      await handlers.observe({'text': 'Falcon status is green', 'role': 'observation'}, _captureContext),
    );
    final current = await corpus.readCorpus();

    expect(response, {
      'locator': isA<String>(),
      'role': 'observation',
      'entryRevision': 1,
      'collectionRevision': before + 1,
      'indexState': 'current',
    });
    final observation = current.observations.single.observations.single;
    expect(observation.id, response['locator']);
    expect(observation.provenance.sourceLocator, 'session:alpha');
    expect(observation.provenance.sourceEvent, 'message:1');
    expect(observation.provenance.audiencePrincipal, 'owner');
    expect(observation.trustLabel, 'untrusted-agent-observation');
    expect((await searchMemory(memory, '"Falcon"')).single.locator, observation.id);
  });

  test('capture records only the provenance its context carries, inventing no origin, event or session', () async {
    handlers = createMemoryHandlers(
      memoryIndex: memory,
      memoryFile: memoryFile,
      corpusService: corpus,
      searchBackend: search,
      now: () => DateTime.utc(2026, 8, 12, 10),
    );
    const request = {'text': 'Gateway observation', 'role': 'observation'};

    await handlers.observe(request, _gatewayContext);
    await handlers.observe(request, _gatewayContext);

    final observations = (await corpus.readCorpus()).observations.single.observations;
    expect(observations.map((entry) => entry.provenance.sourceLocator).toSet(), {'tool:memory_observe'});
    expect(observations.every((entry) => entry.provenance.originKind == null), isTrue);
    expect(observations.every((entry) => entry.provenance.sourceEvent == null), isTrue);
    expect(observations.map((entry) => entry.provenance.caller).toSet(), {'mcp-gateway:memory_observe'});
    expect(observations.every((entry) => entry.provenance.sessionRef == null), isTrue);
  });

  test('learning capture remains canonical and obeys the retention cap', () async {
    final improvement = SelfImprovementService(workspaceDir: workspace.path, maxEntries: 2, corpusService: corpus);
    addTearDown(improvement.dispose);
    handlers = createMemoryHandlers(
      memoryIndex: memory,
      memoryFile: memoryFile,
      corpusService: corpus,
      searchBackend: search,
      selfImprovement: improvement,
    );

    for (var index = 0; index < 3; index++) {
      await handlers.observe({'text': 'Learning $index', 'role': 'learning'}, _captureContext);
    }

    final retained = (await corpus.readCorpus()).learnings!.entries;
    expect(retained.map((entry) => entry.content), unorderedEquals(['Learning 1', 'Learning 2']));
    expect(await searchMemory(memory, '"Learning"'), hasLength(2));
    expect((await searchMemory(memory, '"Learning"')).every((result) => result.role == 'learning'), isTrue);
  });

  test('learning capture survives clock ties and rollback without changing timestamps', () async {
    final improvement = SelfImprovementService(workspaceDir: workspace.path, maxEntries: 2, corpusService: corpus);
    addTearDown(improvement.dispose);
    final ids = [
      '00000000-0000-4000-8000-000000000003',
      '00000000-0000-4000-8000-000000000002',
      '00000000-0000-4000-8000-000000000001',
    ].iterator;
    final at = DateTime.utc(2026, 8, 12, 10);
    final rolledBack = at.subtract(const Duration(hours: 1));
    final times = [at, at, rolledBack].iterator;
    handlers = createMemoryHandlers(
      memoryIndex: memory,
      memoryFile: memoryFile,
      corpusService: corpus,
      searchBackend: search,
      selfImprovement: improvement,
      now: () {
        times.moveNext();
        return times.current;
      },
      createCaptureId: () {
        ids.moveNext();
        return ids.current;
      },
    );

    await handlers.observe({'text': 'Old tie', 'role': 'learning'}, _captureContext);
    await handlers.observe({'text': 'Middle tie', 'role': 'learning'}, _captureContext);
    final response = _json(await handlers.observe({'text': 'New tie', 'role': 'learning'}, _captureContext));

    final retained = (await corpus.readCorpus()).learnings!.entries;
    expect(retained.map((entry) => entry.id), contains(response['locator']));
    expect(retained.map((entry) => entry.content), ['Middle tie', 'New tie']);
    expect(retained.map((entry) => entry.created), [at, rolledBack]);
    expect(retained.map((entry) => entry.updated), [at, rolledBack]);
  });

  test('memory_apply adds through canonical topic identity', () async {
    final response = await _add(handlers, corpus, 'User prefers Dart', 'preferences');
    final current = await corpus.readCorpus();
    final entry = current.topics.single.entries.single;

    expect(response['entryId'], entry.id);
    expect(response['outcome'], 'changed');
    expect(entry.topic, 'preferences');
    final indexed = (await searchMemory(memory, '"Dart"')).single;
    expect(indexed.locator, entry.id);
    expect(indexed.source, entry.id);
    expect(indexed.source, entry.id);
  });

  test('invalid capture input leaves canonical and derived state unchanged', () async {
    final before = await corpus.readCorpus();
    for (final request in [
      {'text': 'value', 'role': 'topic'},
      {'text': '', 'role': 'observation'},
      {'text': 'x' * (maxMemoryCaptureTextLength + 1), 'role': 'observation'},
      {'text': 'value', 'role': 'observation', 'userId': 'other'},
    ]) {
      await expectLater(handlers.observe(request, _captureContext), throwsA(isA<ArgumentError>()));
    }

    expect((await corpus.readCorpus()).index.metadata.revision, before.index.metadata.revision);
    expect(await memory.listRecent(userId: 'owner'), isEmpty);
  });

  test('committed capture reports a degraded index without rolling canonical content back', () async {
    final failing = _IndexFailingBackend(search);
    handlers = createMemoryHandlers(
      memoryIndex: memory,
      memoryFile: memoryFile,
      corpusService: corpus,
      searchBackend: failing,
    );

    final response = _json(
      await handlers.observe({'text': 'Durable despite index failure', 'role': 'observation'}, _captureContext),
    );

    expect(response['indexState'], 'degraded');
    final committed = await corpus.readCorpus();
    expect(committed.observations.single.observations.single.content, contains('Durable'));
    final snapshot = await corpus.snapshot(paths: const [], maxDocuments: 1, maxBytes: 1);
    final reopened = IndexHealthStore(workspaceDir: workspace.path);
    final degraded = await reopened.read(
      canonicalRevision: snapshot.collectionRevision,
      canonicalFingerprint: snapshot.fingerprint,
    );
    expect(degraded.state, IndexHealthState.degraded);
    expect(degraded.failureStage, 'incrementalProjection');

    await reopened.recordHealthy(
      canonicalRevision: snapshot.collectionRevision,
      canonicalFingerprint: snapshot.fingerprint,
    );
    handlers = createMemoryHandlers(
      memoryIndex: memory,
      memoryFile: memoryFile,
      corpusService: corpus,
      searchBackend: search,
    );
    await handlers.observe({'text': 'Complete retry validates parity', 'role': 'observation'}, _captureContext);
    final repairedSnapshot = await corpus.snapshot(paths: const [], maxDocuments: 1, maxBytes: 1);
    expect(
      (await reopened.read(
        canonicalRevision: repairedSnapshot.collectionRevision,
        canonicalFingerprint: repairedSnapshot.fingerprint,
      )).state,
      IndexHealthState.healthy,
    );
  });

  test('search passes natural language unchanged and rejects invalid limits', () async {
    final recording = _RecordingBackend();
    handlers = createMemoryHandlers(
      memoryIndex: memory,
      memoryFile: memoryFile,
      corpusService: corpus,
      searchBackend: recording,
    );

    await handlers.search({'query': '  project "Falcon" AND status?  '}, ownerRead);

    expect(recording.queries, ['  project "Falcon" AND status?  ']);
    for (final limit in [0, 51, 1.5]) {
      await expectLater(handlers.search({'query': 'Falcon', 'limit': limit}, ownerRead), throwsA(isA<ArgumentError>()));
    }
  });

  test('contextual retrieval sends the pinned principal through search and resolution', () async {
    const locator = 'wiki/agent-entry.md';
    final recording = _RecordingBackend()
      ..results = const [MemorySearchResult(text: 'Agent fact', source: locator, score: 0, locator: locator)];
    handlers = createMemoryHandlers(
      memoryIndex: memory,
      memoryFile: memoryFile,
      corpusService: corpus,
      searchBackend: recording,
    );
    final agentContext = (userId: 'agent:a', caller: ownerRead.caller, authority: authority);

    final searched = _json(await handlers.search({'query': 'Agent fact'}, agentContext));
    final read = _json(await handlers.read({'locator': locator}, agentContext));

    expect((searched['results'] as List), isNotEmpty);
    expect((read['results'] as List), isEmpty);
    expect(recording.searchUserIds, ['agent:a']);
    expect(recording.resolveUserIds, ['agent:a']);
  });

  test('search exposes selected-backend degradation without dropping healthy results', () async {
    final backend = _RecordingBackend()
      ..results = const [MemorySearchResult(text: 'Falcon survives', source: 'native', score: 0)]
      ..canonicalRevision = 91
      ..degradedLayers = const ['wiki']
      ..degradations = const [
        MemorySearchDegradation(
          layer: 'wiki',
          locator: 'wiki/oversized.md',
          reason: 'sourceBytes',
          observed: 9,
          limit: 8,
        ),
      ];
    handlers = createMemoryHandlers(
      memoryIndex: memory,
      memoryFile: memoryFile,
      corpusService: corpus,
      searchBackend: backend,
    );

    final response = _json(await handlers.search({'query': 'Falcon'}, ownerRead));

    expect(response['collectionRevision'], 91);
    expect(response['degradedLayers'], ['wiki']);
    expect(response['degradations'], [
      {
        'layer': 'wiki',
        'locator': 'wiki/oversized.md',
        'reason': 'sourceBytes',
        'observed': 9,
        'limit': 8,
        'omittedCount': 0,
      },
    ]);
    expect(response['results'], hasLength(1));
  });

  test('search returns bounded role-discriminated canonical results with distinct locators', () async {
    await _add(handlers, corpus, 'Falcon status shared text', 'falcon');
    await _add(handlers, corpus, 'Falcon status shared text', 'falcon');

    final response = _json(await handlers.search({'query': 'Falcon status'}, ownerRead));
    final results = (response['results'] as List<dynamic>).cast<Map<String, dynamic>>();
    final collectionRevision = response['collectionRevision'] as int;

    expect(collectionRevision, (await corpus.readCorpus()).index.metadata.revision);
    expect(results, hasLength(2));
    expect(results.map((result) => result['locator']).toSet(), hasLength(2));
    expect(results.every((result) => result['role'] == 'topic'), isTrue);
    expect(results.every((result) => result['entryId'] == result['locator']), isTrue);

    final applied = _json(
      await handlers.apply({
        'expectedRevision': collectionRevision,
        'operations': [
          {'kind': 'add', 'correlationId': 'from-search', 'topic': 'falcon', 'content': 'Current revision accepted'},
        ],
      }, _captureContext),
    );
    expect(applied['canonicalOutcome'], 'committed');
    expect(applied['collectionRevision'], collectionRevision + 1);
  });

  test('search backend owns operator encoding and preserves owner scope', () async {
    await _add(handlers, corpus, 'Falcon status searchable', 'falcon');
    await memory.upsert([
      SearchDocument(
        id: 'other-id',
        chunks: const ['Falcon status private'],
        metadata: const {'source': 'other-id', 'role': 'memory', 'provenance': 'unknown'},
        timestamp: DateTime(2026),
      ),
    ], userId: 'other');

    final response = _json(await handlers.search({'query': 'Falcon AND status?'}, ownerRead));
    final results = response['results'] as List<dynamic>;

    expect(results, hasLength(1));
    expect((results.single as Map<String, dynamic>)['snippet'], contains('searchable'));
  });

  test('read round-trips canonical and native wiki locators without fabricating identity', () async {
    final saved = await _add(handlers, corpus, 'Canonical Falcon detail', 'falcon');
    Directory('${workspace.path}/wiki').createSync();
    File('${workspace.path}/wiki/falcon.md').writeAsStringSync('''
---
provenance: human-authored
---
Falcon wiki detail
''');
    final searched = _json(await handlers.search({'query': 'Falcon'}, ownerRead));
    final wiki = (searched['results'] as List<dynamic>).cast<Map<String, dynamic>>().singleWhere(
      (result) => result['role'] == 'wiki',
    );

    final canonicalRead = _json(await handlers.read({'locator': saved['entryId']}, ownerRead));
    final wikiRead = _json(await handlers.read({'locator': wiki['locator']}, ownerRead));

    expect(canonicalRead['collectionRevision'], (await corpus.readCorpus()).index.metadata.revision);
    expect(wikiRead['collectionRevision'], canonicalRead['collectionRevision']);
    expect(((canonicalRead['results'] as List).single as Map)['content'], 'Canonical Falcon detail');
    final native = (wikiRead['results'] as List).single as Map;
    expect(native['role'], 'wiki');
    expect(native['locator'], 'wiki/falcon.md');
    expect(native.containsKey('entryId'), isFalse);
  });

  test('read reopens native inbox locators through their source owner', () async {
    Directory('${workspace.path}/inbox').createSync();
    File('${workspace.path}/inbox/note.md').writeAsStringSync('Native inbox detail');
    handlers = createMemoryHandlers(
      memoryIndex: memory,
      memoryFile: memoryFile,
      corpusService: corpus,
      searchBackend: _AlwaysResolvingBackend(search),
      nativeSourceResolver: const LiveMemorySourceResolver(),
    );

    final inbox = _json(await handlers.read({'locator': 'inbox/note.md'}, ownerRead));

    expect((inbox['results'] as List).single, {
      'role': 'knowledge-inbox',
      'provenance': 'inbox/note.md',
      'locator': 'inbox/note.md',
      'content': 'Native inbox detail',
    });
    expect(_json(await handlers.read({'locator': '99999'}, ownerRead))['results'], isEmpty);
    await expectLater(handlers.read({'locator': '0'}, ownerRead), throwsA(isA<ArgumentError>()));
    await expectLater(handlers.read({'locator': 'inbox/../note.md'}, ownerRead), throwsA(isA<ArgumentError>()));
  });

  test('valid evidence locators without a native resolver are missing', () async {
    final local = createMemoryHandlers(
      memoryIndex: memory,
      memoryFile: memoryFile,
      corpusService: corpus,
      searchBackend: search,
    );
    final missing = await local.read({'locator': 'evidence:git%3Arepo:missing'}, ownerRead);
    expect(_json(missing)['results'], isEmpty);
    await expectLater(
      local.read({'locator': 'evidence:a:b:c'}, ownerRead),
      throwsA(isA<ArgumentError>().having((error) => error.message, 'message', contains('recognized native locator'))),
    );
  });

  test('hidden wiki and inbox reads match the missing-locator response', () async {
    Directory('${workspace.path}/wiki').createSync();
    File('${workspace.path}/wiki/sales.md').writeAsStringSync('---\ndomains: [sales]\n---\nSales release');
    Directory('${workspace.path}/processed').createSync();
    File('${workspace.path}/processed/notes.md').writeAsStringSync('Processed release');
    final filteredRead = (
      userId: 'owner',
      caller: McpCallerContext(
        authorityId: 'test:engineering',
        sourceEvent: 'test',
        turn: TurnProvenance.channel(
          channelType: ChannelType.slack,
          sessionKey: 'test',
          admittingRow: AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0ENG'),
        ),
      ),
      authority: authority,
    );

    for (final (locator, missing, content) in [
      ('wiki/sales.md', 'wiki/missing.md', 'Sales release'),
      ('processed/notes.md', 'processed/missing.md', 'Processed release'),
    ]) {
      final hidden = await handlers.read({'locator': locator}, filteredRead);
      final absent = await handlers.read({'locator': missing}, filteredRead);
      expect(jsonEncode(hidden), jsonEncode(absent));
      expect(_json(hidden)['results'], isEmpty);
      final opened = _json(await handlers.read({'locator': locator}, ownerRead));
      expect(((opened['results'] as List).single as Map)['content'], content);
    }
  });

  test('topic reads are bounded and topic-less role selectors are rejected', () async {
    await _add(handlers, corpus, 'First Falcon detail', 'falcon');
    await _add(handlers, corpus, 'Second Falcon detail', 'falcon');

    final response = _json(await handlers.read({'role': 'topic', 'topic': 'falcon', 'limit': 1}, ownerRead));

    expect(response['results'], hasLength(1));
    await expectLater(
      handlers.read({'role': 'observation', 'topic': 'falcon'}, ownerRead),
      throwsA(isA<ArgumentError>()),
    );
    final staleLocator = const Uuid().v4();
    await memory.upsert([
      SearchDocument(
        id: staleLocator,
        chunks: const ['Stale derived content'],
        metadata: {'source': staleLocator, 'role': 'memory', 'provenance': 'unknown'},
        timestamp: DateTime(2026),
      ),
    ], userId: 'owner');
    expect(_json(await handlers.read({'locator': staleLocator}, ownerRead))['results'], isEmpty);
    expect(_json(await handlers.read({'locator': 'wiki/missing.md'}, ownerRead))['results'], isEmpty);
    await expectLater(handlers.read({'locator': 'not-a-locator'}, ownerRead), throwsA(isA<ArgumentError>()));
    await expectLater(handlers.read({'locator': '../../secret'}, ownerRead), throwsA(isA<ArgumentError>()));
  });

  test('audit records are excluded from search and read surfaces', () async {
    final current = await corpus.readCorpus();
    final entryId = const Uuid().v4();
    await corpus.commit(
      expectedRevision: current.index.metadata.revision,
      replacement: CanonicalMemoryCorpus(
        index: current.index,
        topics: current.topics,
        archive: current.archive,
        observations: current.observations,
        learnings: current.learnings,
        audit: MemoryAuditDocument(
          records: [
            MemoryDeletionAudit(
              entryId: entryId,
              deletedAt: DateTime.utc(2026, 8, 12),
              reason: 'Private audit reason',
              provenance: MemorySourceRef(sourceLocator: 'operator'),
            ),
          ],
        ),
      ),
    );

    expect((_json(await handlers.search({'query': 'Private audit'}, ownerRead))['results'] as List), isEmpty);
    await expectLater(handlers.read({'locator': entryId}, ownerRead), throwsA(isA<ArgumentError>()));
    await expectLater(handlers.read({'locator': 'MEMORY.audit.md'}, ownerRead), throwsA(isA<ArgumentError>()));
  });

  test('read enforces the UTF-8 response ceiling and reports truncation', () async {
    final response = await _add(handlers, corpus, '🦅' * 20000, 'falcon');

    final raw = await handlers.read({'locator': response['entryId']}, ownerRead);
    final encoded = utf8.encode(((raw['content'] as List).single as Map<String, dynamic>)['text'] as String);
    final decoded = _json(raw);

    expect(encoded.length, lessThanOrEqualTo(maxMemoryReadResponseBytes));
    expect(decoded['truncated'], isTrue);
  });

  // A wiki page grows by appending supplement sections, so a head-only cut of
  // an oversized read drops exactly the newest knowledge on the page.
  test('an oversized native read keeps the newest appended content, not only the head', () async {
    Directory('${workspace.path}/wiki').createSync();
    File('${workspace.path}/wiki/grown.md').writeAsStringSync(
      '# Grown\n\nOldest synthesis paragraph.\n\n'
      '${'filler line\n' * 6000}'
      '\n## Supplement from latest.md (2026-08-01)\n\nNewest supplement paragraph.\n',
    );

    final raw = await handlers.read({'locator': 'wiki/grown.md'}, ownerRead);
    final decoded = _json(raw);
    final content = ((decoded['results'] as List).single as Map<String, dynamic>)['content'] as String;

    expect(
      utf8.encode(((raw['content'] as List).single as Map<String, dynamic>)['text'] as String).length,
      lessThanOrEqualTo(maxMemoryReadResponseBytes),
    );
    expect(decoded['truncated'], isTrue);
    expect(content, contains('Oldest synthesis paragraph.'));
    expect(content, contains('Newest supplement paragraph.'));
  });

  // The tail window opens mid-character here (3-byte scalars against an even
  // split), so a cut that ignores UTF-8 boundaries fails to decode at all.
  test('an oversized read splits multibyte content on UTF-8 boundaries', () async {
    Directory('${workspace.path}/wiki').createSync();
    File('${workspace.path}/wiki/multibyte.md').writeAsStringSync('# T\n${'€' * 30000}');

    final raw = await handlers.read({'locator': 'wiki/multibyte.md'}, ownerRead);
    final decoded = _json(raw);

    expect(
      utf8.encode(((raw['content'] as List).single as Map<String, dynamic>)['text'] as String).length,
      lessThanOrEqualTo(maxMemoryReadResponseBytes),
    );
    expect(decoded['truncated'], isTrue);
  });

  test('read rejects metadata that cannot fit and MCP returns a bounded application error', () async {
    Directory('${workspace.path}/wiki').createSync();
    File('${workspace.path}/wiki/oversized.md').writeAsStringSync('''
---
provenance: ${'p' * (maxMemoryReadResponseBytes + 1)}
---
small body
''');

    await expectLater(
      handlers.read({'locator': 'wiki/oversized.md'}, ownerRead),
      throwsA(isA<ArgumentError>().having((error) => '${error.message}', 'message', contains('memory_read'))),
    );
    final protocol = McpProtocolHandler()
      ..registerTool(MemoryReadTool(handler: (args, _) => handlers.read(args, ownerRead)));
    final response = await protocol.handleRequest(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'tools/call',
        'params': {
          'name': 'memory_read',
          'arguments': {'locator': 'wiki/oversized.md'},
        },
      }),
    );

    expect(response, contains('isError'));
    expect(utf8.encode(response!).length, lessThanOrEqualTo(maxMemoryReadResponseBytes));
  });

  test('standalone capture indexes a delta without opening old observation partitions', () async {
    await corpus.manifest();
    await corpus.close();
    const codec = MemoryMarkdownCodec();
    for (var index = 0; index < 1001; index++) {
      final date = DateTime.utc(2020).add(Duration(days: index)).toIso8601String().substring(0, 10);
      final file = File('${workspace.path}/memory/$date.md')..parent.createSync(recursive: true);
      file.writeAsStringSync(codec.render(MemoryObservationDocument(date: date)));
    }
    final reads = <String>[];
    corpus = MemoryCorpusService(workspaceDir: workspace.path, readObserver: reads.add);
    memoryFile = MemoryFileService(baseDir: workspace.path, corpusService: corpus);
    handlers = createMemoryHandlers(
      memoryIndex: memory,
      memoryFile: memoryFile,
      corpusService: corpus,
      searchBackend: search,
      now: () => DateTime.utc(2026, 8, 12, 10),
    );
    await corpus.manifest();
    reads.clear();

    final response = _json(
      await handlers.observe({'text': 'Fresh sparse observation', 'role': 'observation'}, _captureContext),
    );

    expect(response['indexState'], 'degraded');
    expect(reads.where((path) => path.startsWith('memory/20') && path != 'memory/2026-08-12.md'), isEmpty);
    expect(await searchMemory(memory, 'Fresh sparse observation'), hasLength(1));
    final current = await corpus.manifest();
    final health = await IndexHealthStore(workspaceDir: workspace.path)
        .read(canonicalRevision: current.collectionRevision, canonicalFingerprint: current.fingerprint);
    expect(health.state, IndexHealthState.degraded);
  });
}

final class _RecordingBackend implements SearchBackend {
  final queries = <String>[];
  final searchUserIds = <String>[];
  final resolveUserIds = <String>[];
  List<MemorySearchResult> results = const [];
  List<String> degradedLayers = const [];
  List<MemorySearchDegradation> degradations = const [];
  int? canonicalRevision;

  @override
  Future<MemorySearchOutcome> search(
    String query, {
    int limit = 10,
    String userId = 'owner',
    Set<SearchResultLayer>? layers,
    DomainLabels? anyLabelOf,
  }) async {
    queries.add(query);
    searchUserIds.add(userId);
    return MemorySearchOutcome(
      results: results,
      degradedLayers: degradedLayers,
      degradations: degradations,
      canonicalRevision: canonicalRevision,
    );
  }

  @override
  Future<MemorySearchResult?> resolve(String locator, {String userId = 'owner'}) async {
    resolveUserIds.add(userId);
    return null;
  }

  @override
  Future<void> indexAfterWrite() async {}
}

final class _IndexFailingBackend implements SearchBackend {
  new(this.delegate);

  final SearchBackend delegate;

  @override
  Future<void> indexAfterWrite() => throw StateError('injected index failure');

  @override
  Future<MemorySearchResult?> resolve(String locator, {String userId = 'owner'}) =>
      delegate.resolve(locator, userId: userId);

  @override
  Future<MemorySearchOutcome> search(
    String query, {
    int limit = 10,
    String userId = 'owner',
    Set<SearchResultLayer>? layers,
    DomainLabels? anyLabelOf,
  }) => delegate.search(query, limit: limit, userId: userId, layers: layers, anyLabelOf: anyLabelOf);
}

final class _AlwaysResolvingBackend implements SearchBackend {
  const new(this.delegate);

  final SearchBackend delegate;

  @override
  Future<void> indexAfterWrite() => delegate.indexAfterWrite();

  @override
  Future<MemorySearchResult?> resolve(String locator, {String userId = 'owner'}) async =>
      MemorySearchResult(text: 'stale derived result', source: locator, score: 0, locator: locator);

  @override
  Future<MemorySearchOutcome> search(
    String query, {
    int limit = 10,
    String userId = 'owner',
    Set<SearchResultLayer>? layers,
    DomainLabels? anyLabelOf,
  }) => delegate.search(query, limit: limit, userId: userId, layers: layers, anyLabelOf: anyLabelOf);
}
