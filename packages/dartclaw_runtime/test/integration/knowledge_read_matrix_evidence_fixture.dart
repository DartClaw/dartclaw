part of 'knowledge_read_matrix_postgres_live_test.dart';

Future<void> _proveEvidenceMemory(
  DartclawRuntime runtime,
  DartclawConfig config,
  DatabaseBackend backend, {
  required McpProtocolHandler plain,
  required McpProtocolHandler agent,
}) async {
  String locator(String id) => 'evidence:git%3Adartclaw:$id';
  String url(String id) => 'https://example.test/dartclaw/commit/$id';
  const author = 'Kim Example';
  const release = {'query': 'release'};
  const missingId = 'missing';
  final evidence = EvidenceStore(backend);
  final kg = TemporalKnowledgeGraphService(backend);
  final workspace = config.workspaceDir;
  final inbox = KnowledgeInboxService(
    workspaceDir: workspace,
    wiki: WikiPageStore(workspaceDir: workspace),
    turns: FakeTurnManager(),
    sessions: runtime.sessionService,
    kg: kg,
    evidence: evidence,
    onMemoryObserve: (_, _) async => const {},
  );
  final dropFile = File(p.join(workspace, 'inbox', 'repo-log.evidence.jsonl'));
  dropFile.parent.createSync(recursive: true);
  File(p.join(workspace, 'wiki', 'release.md'))
      .writeAsStringSync('---\nprovenance: human-authored\n---\nRelease notes.');

  Map<String, Object?> row(String id, List<String> domains, String body) => {
    'external_id': id,
    'body': body,
    'url': url(id),
    'author': author,
    'created_at': '2026-11-01T10:00:00Z',
    'domains': domains,
  };

  Future<void> ingest(List<Map<String, Object?>> rows) async {
    dropFile.writeAsStringSync(['{"source":"git:dartclaw","mode":"snapshot"}', ...rows.map(jsonEncode)].join('\n'));
    final result = await inbox.runOnce(requireStable: false);
    expect(result.processed, ['repo-log.evidence.jsonl'], reason: result.summary);
  }

  Future<String> callOwner(String tool, Map<String, Object?> args) async {
    final response = await runtime.server!.handler(
      Request(
        'POST',
        Uri.parse('http://localhost/mcp'),
        headers: {'host': 'localhost', 'authorization': 'Bearer $_gatewayToken', 'content-type': 'application/json'},
        body: jsonEncode({
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'tools/call',
          'params': {'name': tool, 'arguments': args},
        }),
      ),
    );
    expect(response.statusCode, 200);
    final reply = jsonDecode(await response.readAsString()) as Map<String, dynamic>;
    expect(reply['error'], isNull);
    final result = reply['result'] as Map<String, dynamic>;
    expect(result['isError'], isNot(true), reason: resultText(result));
    return resultText(result);
  }

  Future<String> callChannel(McpProtocolHandler caller, String tool, Map<String, Object?> args) async {
    final result = toolResult(await callTool(caller, tool, arguments: args));
    expect(result['isError'], isNot(true), reason: resultText(result));
    return resultText(result);
  }

  List<Map<String, dynamic>> records(String raw) =>
      ((jsonDecode(raw) as Map<String, dynamic>)['results'] as List).cast<Map<String, dynamic>>();
  List<String> evidenceIds(String raw) =>
      records(raw)
          .where((result) => result['role'] == 'evidence')
          .map((result) => result['locator'] as String)
          .toList();
  Future<String> ownerRead(String id) => callOwner('memory_read', {'locator': locator(id)});
  Future<String> channelRead(McpProtocolHandler caller, String id) =>
      callChannel(caller, 'memory_read', {'locator': locator(id)});

  void expectAttribution(Map<String, dynamic> record, String id) {
    expect(record, containsPair('role', 'evidence'));
    expect(record, containsPair('provenance', 'third-party'));
    expect(record, containsPair('locator', locator(id)));
    expect(record, containsPair('url', url(id)));
    expect(record, containsPair('author', author));
  }

  final a = row('a', ['eng'], 'release A');
  final b = row('b', ['sales'], 'release B');
  final open = row('open', [], 'release open');
  await ingest([a, b, open]);
  final initial = await callOwner('memory_search', release);
  expect(records(initial).map((record) => record['locator']), contains('wiki/release.md'));
  expect(evidenceIds(initial), unorderedEquals([locator('a'), locator('b'), locator('open')]));
  expect(await callChannel(plain, 'memory_search', release), initial);
  expect(evidenceIds(await callChannel(agent, 'memory_search', release)), isEmpty);
  final agentMissing = await channelRead(agent, missingId);
  expect(records(agentMissing), isEmpty);
  for (final (id, body) in [('a', 'release A'), ('b', 'release B'), ('open', 'release open')]) {
    expectAttribution(records(initial).singleWhere((record) => record['locator'] == locator(id)), id);
    final raw = await ownerRead(id);
    final read = records(raw).single;
    expectAttribution(read, id);
    expect(read['content'], body);
    expect(await channelRead(plain, id), raw);
    expect(await channelRead(agent, id), agentMissing, reason: id);
  }

  await ingest([b, open]);
  expect(evidenceIds(await callOwner('memory_search', release)), unorderedEquals([locator('b'), locator('open')]));
  expect(await ownerRead('a'), await ownerRead(missingId));
  await ingest([
    row('a', ['eng'], 'rollout A'),
    b,
    open,
  ]);
  expect(evidenceIds(await callOwner('memory_search', {'query': 'rollout'})), [locator('a')]);
  expect(evidenceIds(await callOwner('memory_search', release)), unorderedEquals([locator('b'), locator('open')]));
  expect(records(await ownerRead('a')).single['content'], 'rollout A');
  await ingest([
    row('a', ['sales'], 'rollout A'),
    b,
    open,
  ]);
  expect(evidenceIds(await callOwner('memory_search', {'query': 'rollout'})), [locator('a')]);

  await ingest([
    row('tombstone', ['eng'], 'release retired'),
  ]);
  await ingest([
    for (var i = 0; i < 30; i++) row('sale-$i', ['sales'], ('release ' * 40).trim()),
    row('eng-1', ['eng'], ('release ' * 10).trim()),
    row('eng-2', ['eng'], ('release ' * 9).trim()),
    row('eng-3', ['eng'], ('release ' * 8).trim()),
    row('eng-4', ['eng'], ('release ' * 7).trim()),
    row('both', ['eng', 'sales'], ('release ' * 6).trim()),
    row('public', ['public'], 'release'),
    open,
  ]);

  final direct = KnowledgeReadAuthority(
    kg: kg,
    mcpClients: const [],
    evidence: evidence,
    allowlistRows: GroupConfigResolver.fromChannelEntries({
      ChannelType.slack: [
        GroupEntry(
          id: 'C0ENG',
          domains: DomainLabels.parse(['eng'], field: 'domains'),
        ),
        const GroupEntry(id: 'C0NONE', domains: DomainLabels.empty),
      ],
    }),
  );
  final evidenceIndex = PostgresFtsIndex(
    backend,
    table: PostgresFtsTable.evidenceChunks,
    language: config.database.ftsLanguage,
  );
  final personalIndex = PostgresFtsIndex(
    backend,
    table: PostgresFtsTable.memoryChunks,
    language: config.database.ftsLanguage,
  );
  final handlers = createMemoryHandlers(
    memoryIndex: personalIndex,
    memoryFile: MemoryFileService(baseDir: workspace),
    searchBackend: createSearchBackend(
      index: personalIndex,
      evidence: EvidenceProjection.bindLexicalSearch(evidenceIndex),
    ),
    nativeSourceResolver: const LiveMemorySourceResolver(),
  );
  for (final (group, ranked, readable) in [
    ('C0ENG', ['eng-1', 'eng-2', 'eng-3', 'eng-4', 'both'], {'eng-1', 'eng-2', 'eng-3', 'eng-4', 'both', 'public'}),
    ('C0NONE', ['public'], {'public'}),
  ]) {
    final caller = McpCallerContext(
      authorityId: mcpStewardPrincipal,
      sourceEvent: 'test',
      turn: TurnProvenance.channel(
        channelType: ChannelType.slack,
        sessionKey: 'agent:main:slack:group:$group',
        admittingRow: AllowlistRowRef(ChannelType.slack, AllowlistKind.group, group),
      ),
    );
    final context = (userId: 'owner', caller: caller, authority: direct);
    final result = await handlers.search({...release, 'limit': 5}, context);
    expect(evidenceIds(resultText(result)), ranked.map(locator), reason: group);
    final missing = await handlers.read({'locator': locator(missingId)}, context);
    expect(records(resultText(missing)), isEmpty);
    for (final id in ['eng-1', 'eng-2', 'eng-3', 'eng-4', 'both', 'public', 'sale-0', 'open', 'tombstone']) {
      final read = await handlers.read({'locator': locator(id)}, context);
      if (readable.contains(id)) {
        expectAttribution(records(resultText(read)).single, id);
      } else {
        expect(jsonEncode(read), jsonEncode(missing), reason: '$group $id');
      }
    }
  }

  final matrix = await callOwner('memory_search', {...release, 'limit': 50});
  const representatives = ['eng-1', 'eng-2', 'eng-3', 'eng-4', 'both', 'public', 'sale-0', 'open'];
  expect(
    evidenceIds(matrix),
    unorderedEquals([
      for (var i = 0; i < 30; i++) locator('sale-$i'),
      for (final id in ['eng-1', 'eng-2', 'eng-3', 'eng-4', 'both', 'public', 'open']) locator(id),
    ]),
  );
  expect(await callChannel(plain, 'memory_search', {...release, 'limit': 50}), matrix);
  expect(evidenceIds(await callChannel(agent, 'memory_search', {...release, 'limit': 50})), isEmpty);
  for (final id in representatives) {
    final opened = await ownerRead(id);
    expectAttribution(records(opened).single, id);
    expect(await channelRead(plain, id), opened);
    expect(await channelRead(agent, id), agentMissing, reason: id);
  }
  expect(await ownerRead('tombstone'), await ownerRead(missingId));
  expect(await channelRead(plain, 'tombstone'), await channelRead(plain, missingId));
  expect(await channelRead(agent, 'tombstone'), agentMissing);
}
