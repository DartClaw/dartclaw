import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_core/src/memory/memory_corpus_service.dart' show MemoryCorpusTransition;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show DartclawRuntime, ResolvedAssets, AssetSource;
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart' show McpCaller, McpCallerContext, mcpStewardPrincipal;
import 'package:dartclaw_runtime/src/memory_handlers.dart' show createMemoryHandlers;
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_runtime/src/templates/loader.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../mcp/mcp_test_support.dart' show callTool, harnessRunning, resultPayload, resultText, toolResult;
import '../test_utils.dart';
import '../web/pages/memory_review_page_support.dart';
import 'memory_review_fixture.dart';

void main() {
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(resetTemplates);

  test('recovers a committed reversal before reconciling its index', () async {
    final fixture = await ReviewFixture.open();
    final pending = await fixture.prepare();
    expect((await fixture.decide(pending)).json['status'], 'saved');
    final approved = await fixture.corpus.readCorpus();
    final entries = {for (final topic in approved.topics) topic.topic: topic.entries.single};
    final launch = entries['launch']!;
    final assignment = entries['actions']!;
    final page = await wireReviewMemoryPage(fixture);
    final oldIndex = InMemoryFullTextIndex();
    final hybrid = await _openHybrid(fixture, oldIndex);
    fixture.projection = hybrid.projectionCurrent;
    expect(await hybrid.projectionCurrent(), isTrue);
    final uri = reversalUri(fixture, pending['id'] as String);
    final preview = await reversalRequest(page, uri);
    final decision = preview['decision'] as String;
    expect((await oldIndex.search('Thursday', userId: 'owner')).single.id, launch.id);
    expect((await oldIndex.search('room', userId: 'owner')).single.id, assignment.id);
    expect(await hybrid.vectorIds(), containsAll([launch.id, assignment.id]));

    final evidenceStarted = Completer<void>();
    final evidenceFinished = Completer<void>();
    final search = ComposedSearchBackend(
      personal: LexicalSearchBackend(index: oldIndex),
      indexHealthProbe: () async {
        final manifest = await fixture.corpus.manifest();
        return hybrid.storage.ownerMemoryContext.health.read(
          canonicalRevision: manifest.collectionRevision,
          canonicalFingerprint: manifest.fingerprint,
        );
      },
      evidence: (_, {required limit, anyLabelOf, diagnostics}) async {
        evidenceStarted.complete();
        await evidenceFinished.future;
        return const [];
      },
    );
    final memory = createMemoryHandlers(
      memoryIndex: oldIndex,
      memoryFile: hybrid.storage.ownerMemoryContext.file,
      searchBackend: search,
    );
    final pendingSearch = memory.search(
      {'query': 'Thursday'},
      (
        userId: 'owner',
        caller: const McpCallerContext(authorityId: mcpStewardPrincipal, sourceEvent: 'test'),
        authority: KnowledgeReadAuthority(kg: hybrid.storage.kg, mcpClients: const []),
      ),
    );
    await evidenceStarted.future.timeout(const Duration(seconds: 5));
    try {
      fixture.crashAt = MemoryCorpusTransition.commitMarkerReplaced;
      expect((await reversalRequest(page, uri, decision: decision))['status'], 'outcomeUnknown');
    } finally {
      evidenceFinished.complete();
    }
    final response = (await pendingSearch)['content'] as List;
    final searchPayload = jsonDecode((response.single as Map)['text'] as String) as Map;
    expect(searchPayload['results'], isEmpty);
    expect(searchPayload['collectionRevision'], fixture.base + 2);
    expect(searchPayload['degradedLayers'], contains('memory'));
    await fixture.reopen();
    final reopenedPage = await wireReviewMemoryPage(fixture, existingStorage: page.storage);
    fixture.projection = hybrid.projectionCurrent;
    final outcomes = await Future.wait([
      reversalRequest(reopenedPage, uri, decision: decision),
      reversalRequest(reopenedPage, uri, decision: decision),
    ]);
    final saved = outcomes.first;
    expect(outcomes.last, saved);
    expect(saved['status'], 'reversed');
    expect(saved['receipt'], containsPair('effective_changes', 2));
    expect(saved['search_current'], isFalse);
    expect(await fixture.values, ['Monday']);
    expect((await fixture.corpus.manifest()).collectionRevision, fixture.base + 2);
    expect((await oldIndex.search('Thursday', userId: 'owner')).single.id, launch.id);
    expect(await hybrid.vectorIds(), contains(assignment.id));
    for (final query in ['Thursday', 'room']) {
      final result = await hybrid.storage.searchBackend.search(query);
      expect(result.results, isEmpty);
      expect(result.degradations.map((item) => item.reason), contains('indexNotCurrent'));
    }
    expect(await fixture.corpus.selectRecord(assignment.id, role: MemoryRole.topic), isNull);

    final repairedIndex = InMemoryFullTextIndex();
    final reconciled = await _openHybrid(fixture, repairedIndex);
    fixture.projection = reconciled.projectionCurrent;
    final result = await reconciled.storage.searchBackend.search('Monday');
    final restored = result.results.single;
    expect(restored.entryId, launch.id);
    expect(restored.entryRevision, launch.revision + 1);
    expect(restored.role, 'topic');
    expect(restored.snippet, 'Monday');
    expect(await repairedIndex.search('Thursday', userId: 'owner'), isEmpty);
    expect(await reconciled.vectorIds(), [launch.id]);
    final indexed = await reversalRequest(reopenedPage, uri, decision: decision);
    expect(indexed['receipt'], saved['receipt']);
    expect(indexed['search_current'], isTrue);
    await fixture.otherEdit();
    expect((await reversalRequest(reopenedPage, uri, decision: decision))['receipt'], saved['receipt']);
    expect((await reversalRequest(reopenedPage, uri, decision: 'foreign action'))['status'], 'unavailable');
    expect((await fixture.corpus.manifest()).collectionRevision, fixture.base + 3);
    expect(fixture.calls, 1);
  });

  test('recovers a committed reversal before reconciling its index only with its exact witness', () async {
    final fixture = await ReviewFixture.open();
    final pending = await fixture.prepare();
    expect((await fixture.decide(pending)).json['status'], 'saved');
    final page = await wireReviewMemoryPage(fixture);
    final uri = reversalUri(fixture, pending['id'] as String);
    final decision = (await reversalRequest(page, uri))['decision'] as String;
    fixture.crashAt = MemoryCorpusTransition.beforeCommitMarker;
    expect((await reversalRequest(page, uri, decision: decision))['status'], 'outcomeUnknown');
    await fixture.reopen();
    expect(await fixture.values, ['Book the room', 'Thursday']);
    await fixture.otherEdit();
    expect((await fixture.corpus.manifest()).collectionRevision, fixture.base + 2);
    final reopened = await wireReviewMemoryPage(fixture);
    final blocked = await reversalRequest(reopened, uri, decision: decision);
    expect(blocked['status'], 'blocked');
    expect(blocked, isNot(contains('receipt')));
    expect(await fixture.values, ['Book the room', 'Thursday', 'Unrelated edit']);
    expect(fixture.calls, 1);
  });

  test('recalls the approved value then the restored value in fresh chats', () async {
    final fixture = await ReviewFixture.open();
    final launch = (await fixture.corpus.readCorpus()).topics.single.entries.single;
    await MemoryFileService(baseDir: fixture.corpus.workspaceDir, corpusService: fixture.corpus).appendDailyLog(
      'Monday was proposed earlier',
      source: MemorySourceRef(
        originKind: MemoryOriginKind.dailyLog,
        sourceLocator: 'earlier-proposal',
        sourceEvent: 'turn:proposal',
        caller: 'owner',
        sessionRef: fixture.sessionId,
        audiencePrincipal: 'owner',
      ),
    );
    final observation = (await fixture.corpus.readCorpus()).observations.single.observations.single;
    final runtime = await _RecallRuntime.open(fixture);
    final baseRevision = (await fixture.corpus.manifest()).collectionRevision;
    final mcp = runtime.app.server!.mcpHandler;
    final tools = mcp.forCaller(McpCaller.deployment);
    Future<List<Map<String, dynamic>>> read(String locator) async {
      final rpc = await callTool(tools, 'memory_read', arguments: {'locator': locator});
      return (resultPayload(toolResult(rpc))['results'] as List).cast<Map<String, dynamic>>();
    }

    Future<List<Map<String, dynamic>>> search(String query) async {
      final rpc = await callTool(tools, 'memory_search', arguments: {'query': query});
      return (resultPayload(toolResult(rpc))['results'] as List).cast<Map<String, dynamic>>();
    }

    Future<void> check(String day, int entryRevision, {String? assignment}) async {
      final prompt = await runtime.ask('When is the launch and who will book the room?');
      expect(prompt, contains('"$day"'));
      expect(prompt, isNot(contains(day == 'Monday' ? '"Thursday"' : '"Monday"')));
      expect(prompt, isNot(contains('Monday was proposed earlier')));
      if (assignment == null) {
        expect(prompt, isNot(contains('Book the room')));
      } else {
        expect(prompt, contains('Book the room'));
        expect((await read(assignment)).single, containsPair('content', 'Book the room'));
        expect((await search('Book the room')).single, containsPair('entryId', assignment));
      }
      final current = (await read(launch.id)).single;
      expect(current, containsPair('content', day));
      expect(current, containsPair('entryRevision', entryRevision));
      final hit = (await search(day)).singleWhere((row) => row['role'] == 'topic');
      expect(hit, containsPair('locator', launch.id));
      expect(hit, containsPair('entryRevision', entryRevision));
      final monday = await search('Monday');
      expect(monday, contains(allOf(containsPair('role', 'observation'), containsPair('locator', observation.id))));
      if (day == 'Thursday') expect(monday.every((row) => row['role'] == 'observation'), isTrue);
      if (assignment == null) expect(await search('Book the room'), isEmpty);
    }

    await check('Monday', launch.revision);
    final rejected = await runtime.prepare();
    final rejectedDecision = await runtime.decision(rejected, 'reject');
    expect(rejectedDecision['status'], 'rejected');
    expect(runtime.dispatches, 2);
    await check('Monday', launch.revision);

    await fixture.exchange('Confirmed Thursday. Book the room. Keep the unannounced venue pending.');
    final active = await runtime.prepare();
    expect(active['id'], isNot(rejected['id']));
    final beforeJobs = runtime.dispatches;
    final activity = await runtime.jobInput('memory-journal', 'ACTIVITY');
    final curation = await runtime.jobInput('memory-curation', 'MEMORY SNAPSHOT');
    expect(runtime.dispatches, beforeJobs + 2);
    expect(activity.toString(), contains('Monday was proposed earlier'));
    expect(curation.toString(), contains('Monday was proposed earlier'));
    for (final packet in [activity, curation]) {
      expect(packet.toString(), isNot(contains('Book the room')));
      expect(packet.toString(), isNot(contains('Thursday')));
      expect(packet.toString(), isNot(contains('unannounced venue')));
    }
    expect((await fixture.corpus.manifest()).collectionRevision, baseRevision);
    expect(await fixture.values, ['Monday']);

    final saved = await runtime.decision(active, 'approve');
    expect(saved['status'], 'saved');
    expect(saved['receipt'], containsPair('proposal_id', active['id']));
    expect(saved['receipt'], containsPair('effective_changes', 2));
    expect((await fixture.corpus.manifest()).collectionRevision, baseRevision + 1);
    final assignment = (await fixture.corpus.readCorpus()).topics
        .singleWhere((topic) => topic.topic == 'actions')
        .entries
        .single
        .id;
    await check('Thursday', launch.revision + 1, assignment: assignment);

    final siblingSession = await runtime.app.sessionService.createSession();
    final sibling = mcp.forCaller(
      harnessRunning(
        () => TurnProvenance.channel(
          channelType: ChannelType.slack,
          sessionKey: 'sibling-thread',
          admittingRow: AllowlistRowRef.parse('channel:slack:group:C0SIBLING'),
        ),
        sessionId: siblingSession.id,
      ),
    );
    final siblingRead = toolResult(await callTool(sibling, 'memory_read', arguments: {'locator': launch.id}));
    expect(siblingRead['isError'], isTrue);
    expect(resultText(siblingRead), isNot(anyOf(contains('Thursday'), contains(launch.id))));
    final named = await runtime.named('context_research', {'query': 'Thursday'});
    expect(named, contains('no_sources_found'));
    expect(named, isNot(anyOf(contains('Book the room'), contains(launch.id), contains(assignment))));
    final disallowed = await runtime.named('memory_read', {'locator': assignment});
    expect(disallowed, contains('error'));
    expect(disallowed, isNot(anyOf(contains('Book the room'), contains(assignment))));

    final reversals = reversalUri(fixture, active['id'] as String).toString().substring('http://localhost'.length);
    final preview = await runtime.request('GET', reversals);
    final beforeReversal = runtime.dispatches;
    final reversed = await runtime.request('POST', reversals, body: {'decision': preview['decision']});
    expect(runtime.dispatches, beforeReversal);
    expect(reversed['status'], 'reversed');
    expect(reversed['receipt'], containsPair('effective_changes', 2));
    expect(reversed['receipt'], containsPair('restored_entries', 1));
    expect(reversed['receipt'], containsPair('removed_entries', 1));
    expect(await runtime.decision(active, 'check'), saved);
    expect((await fixture.corpus.manifest()).collectionRevision, baseRevision + 2);
    await check('Monday', launch.revision + 2);
    final removed = toolResult(await callTool(tools, 'memory_read', arguments: {'locator': assignment}));
    expect(removed['isError'], isTrue);
    expect(resultText(removed), contains('audit records are not model-readable'));
    expect(resultText(removed), isNot(contains('Book the room')));
  });
}

typedef _HybridFixture = ({
  StorageWiring storage,
  Future<List<String>> Function() vectorIds,
  Future<bool> Function() projectionCurrent,
});

Future<_HybridFixture> _openHybrid(ReviewFixture fixture, InMemoryFullTextIndex memoryIndex) async {
  final backend = PostgresVectorTestBackend();
  final eventBus = EventBus();
  final storage = StorageWiring(
    config: DartclawConfig(
      server: ServerConfig(dataDir: fixture.root.path),
      search: const SearchConfig(backend: 'hybrid'),
    ),
    eventBus: eventBus,
    taskBackendFactory: (_) async => backend,
    taskBackendIsPrepared: true,
    searchIndexFactory: (_, table, {required withinTransaction}) =>
        table == PostgresFtsTable.memoryChunks ? memoryIndex : InMemoryFullTextIndex(),
    embeddingProviderFactory: () => const CallbackEmbeddingProvider(),
    exitFn: (code) => fail('Unexpected startup exit $code'),
  );
  await storage.wire();
  addTearDown(() async {
    await storage.messages.dispose();
    await storage.dispose();
    await eventBus.dispose();
  });
  final vector = PostgresVectorIndex(backend, table: VectorTable.memoryChunks);
  return (
    storage: storage,
    projectionCurrent: () async {
      final status = await fixture.corpus.manifest();
      final health = await storage.ownerMemoryContext.health.read(
        canonicalRevision: status.collectionRevision,
        canonicalFingerprint: status.fingerprint,
      );
      return health.isCurrent(status.collectionRevision, status.fingerprint);
    },
    vectorIds: () async => (await vector.search(
      [1, 0],
      userId: 'owner',
      modelFingerprint: 'test-model',
    )).map((match) => match.documentId).toList(),
  );
}

final class _RecallRuntime {
  new(this.fixture);
  final ReviewFixture fixture;
  final workers = <FakeAgentHarness>[];
  late final DartclawRuntime app;
  int get dispatches => workers.fold(0, (total, worker) => total + worker.turnCallCount);
  static const _client = McpClientConfig(name: 'ide', tokenReference: 'IDE_TOKEN', token: 'named-reader');

  static Future<_RecallRuntime> open(ReviewFixture fixture) async {
    final runtime = _RecallRuntime(fixture);
    final root = fixture.root.path;
    final config = DartclawConfig(
      server: ServerConfig(dataDir: root),
      credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'fixture-key')}),
      providers: ProvidersConfig(
        entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1)},
      ),
      memory: MemoryConfig(journalEnabled: true, curationEnabled: true),
      gateway: const GatewayConfig(token: ReviewFixture.token, mcpClients: [_client]),
      security: const SecurityConfig(contentGuardEnabled: false),
    );
    final indices = <PostgresFtsTable, InMemoryFullTextIndex>{};
    runtime.app = await DartclawRuntime.build(
      config,
      dataDir: root,
      runtimeCwd: root,
      port: 0,
      harnessFactory: HarnessFactory()
        ..register('claude', (_) {
          final worker = FakeAgentHarness(supportsStructuredOutput: true, supportsNoWorkTools: true);
          runtime.workers.add(worker);
          return worker;
        }),
      taskBackendFactory: (_) async => openPreparedTaskBackend(),
      taskBackendIsPrepared: true,
      searchIndexFactory: (_, table, {required withinTransaction}) =>
          indices.putIfAbsent(table, InMemoryFullTextIndex.new),
      resolvedAssets: ResolvedAssets.fromSourceTree(
        templatesDir: await resolveTemplatesDir(),
        staticDir: await resolveStaticDir(),
        source: AssetSource.sourceTreeDefault,
      ),
      resolvedConfigPath: p.join(root, 'dartclaw.yaml'),
      messageRedactor: MessageRedactor(),
      runWorkflowSkillsBootstrap: false,
      stderrLine: (_) {},
      exitFn: (code) => fail('Unexpected startup exit $code'),
    );
    addTearDown(() async {
      for (final worker in runtime.workers.where((worker) => worker.hasPendingTurn)) {
        worker.completeSuccess(const TurnResult(finalText: 'Closing'));
      }
      await runtime.app.shutdown();
    });
    runtime.app.scheduleService!.start();
    return runtime;
  }

  Future<String> ask(String question) async {
    final session = await app.sessionService.createSession();
    final turns = app.server!.turns;
    final turn = await turns.startTurn(
      session.id,
      [
        {'role': 'user', 'content': question},
      ],
      promptScope: PromptScope.primary,
      provenance: const TurnProvenance.web(),
    );
    final worker = await _invocation();
    expect(worker.lastSessionId, session.id);
    expect(worker.lastMessages!.single['content'], question);
    final prompt = worker.lastSystemPrompt!;
    worker.completeSuccess(const TurnResult(finalText: 'Checked current memory.'));
    expect((await turns.waitForOutcome(session.id, turn)).status, TurnStatus.completed);
    return prompt;
  }

  Future<Map<String, dynamic>> prepare() async {
    final pending = request('POST', '/api/sessions/${fixture.sessionId}/summary');
    final worker = await _invocation();
    final input = jsonDecode(worker.lastMessages!.single['content'] as String) as Map;
    final source = (input['new_originals'] as List).last['message_id'] as String;
    final entry = (await fixture.corpus.readCorpus()).topics.single.entries.single;
    worker.completeSuccess(
      TurnResult(
        structuredOutput: {
          'findings': [],
          'changes': [
            {
              'entry_id': entry.id,
              'topic': 'launch',
              'summary': 'Confirmed launch',
              'after': 'Thursday',
              'reason': 'Latest decision',
              'sources': [source],
            },
            {
              'entry_id': null,
              'topic': 'actions',
              'summary': 'Assigned action',
              'after': 'Book the room',
              'reason': 'Owner assignment',
              'sources': [source],
            },
          ],
        },
      ),
    );
    final prepared = await pending;
    final id = (prepared['summary'] as Map)['review_id'] as String;
    return request('GET', fixture.reviewPath(id));
  }

  Future<Map<String, dynamic>> decision(Map<String, dynamic> review, String action) => request(
    'POST',
    '${fixture.reviewPath(review['id'] as String)}/decision',
    body: {'action': action, 'decision': review['decision']},
  );

  Future<Object?> jobInput(String id, String label) async {
    final scheduler = app.scheduleService!;
    final job = scheduler.jobsForTesting.singleWhere((job) => job.id == id);
    final done = scheduler.executeJobForTesting(job);
    final worker = await _invocation();
    final content = worker.lastMessages!.single['content'] as String;
    final data = RegExp('BEGIN UNTRUSTED $label BASE64URL ---\\n([^\\n]+)').firstMatch(content)!.group(1)!;
    worker.completeSuccess(const TurnResult(finalText: 'No eligible changes.'));
    await done;
    return jsonDecode(utf8.decode(base64Url.decode(data)));
  }

  Future<String> named(String tool, Map<String, Object?> arguments) async => jsonEncode(
    await request(
      'POST',
      '/mcp',
      token: _client.token,
      body: {
        'jsonrpc': '2.0',
        'id': 42,
        'method': 'tools/call',
        'params': {'name': tool, 'arguments': arguments},
      },
    ),
  );

  Future<Map<String, dynamic>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    String token = ReviewFixture.token,
  }) async {
    final response = await app.server!.handler(
      Request(
        method,
        Uri.parse('http://localhost$path'),
        headers: {'authorization': 'Bearer $token', if (body != null) 'content-type': 'application/json'},
        body: body == null ? null : jsonEncode(body),
      ),
    );
    final text = await response.readAsString();
    expect(response.statusCode, 200, reason: '$path $text');
    return jsonDecode(text) as Map<String, dynamic>;
  }

  Future<FakeAgentHarness> _invocation() async {
    await Stream<void>.periodic(const Duration(milliseconds: 4))
        .firstWhere((_) => workers.any((worker) => worker.hasPendingTurn))
        .timeout(const Duration(seconds: 5));
    return workers.singleWhere((worker) => worker.hasPendingTurn);
  }
}
