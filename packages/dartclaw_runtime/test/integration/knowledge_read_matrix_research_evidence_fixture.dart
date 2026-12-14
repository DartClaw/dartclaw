part of 'knowledge_read_matrix_postgres_live_test.dart';

Future<void> _proveEvidenceResearch({
  required DartclawRuntime runtime,
  required DartclawConfig config,
  required DatabaseBackend backend,
  required KnowledgeReadAuthority authority,
  required bool toolless,
  required Future<String> Function(String, McpCaller, {String? bearer, String query}) read,
  required List<List<Map<String, dynamic>>> syntheses,
  required Map<String, McpCaller> readers,
}) async {
  const source = 'git:dartclaw';
  const author = 'kim';
  const moved = 'release moved to Tuesdays';
  const friday = 'release runs on Fridays';
  String locator(String id) => EvidenceLocator(source, id).toString();
  String url(String id) => 'https://example.test/dartclaw/commit/$id';

  final workspace = config.workspaceDir;
  final inbox = KnowledgeInboxService(
    workspaceDir: workspace,
    wiki: WikiPageStore(workspaceDir: workspace),
    turns: FakeTurnManager(),
    sessions: runtime.sessionService,
    kg: TemporalKnowledgeGraphService(backend),
    evidence: EvidenceStore(backend),
    onMemoryObserve: (_, _) async => const {},
  );
  final drop = File(p.join(workspace, 'inbox', 'git-release.evidence.jsonl'));
  drop.parent.createSync(recursive: true);
  File(p.join(workspace, 'wiki', 'eng.md')).writeAsStringSync('---\ndomains: [eng]\n---\n$friday');

  Map<String, Object?> row(String id, List<String> domains, String body) => {
    'external_id': id,
    'body': body,
    'url': url(id),
    'author': author,
    'created_at': '2026-11-01T10:00:00Z',
    'domains': domains,
  };
  Future<void> ingest(List<Map<String, Object?>> rows) async {
    drop.writeAsStringSync(['{"source":"$source","mode":"snapshot"}', ...rows.map(jsonEncode)].join('\n'));
    final result = await inbox.runOnce(requireStable: false);
    expect(result.processed, [p.basename(drop.path)], reason: result.summary);
  }

  final release = [
    row('eng', ['eng'], moved),
    row('sales', ['sales'], 'release sales'),
    row('public', ['public'], 'release public'),
    row('open', [], 'release repository'),
  ];
  final pricing = row('sales-price', ['sales'], 'pricing in sales');
  await ingest([
    ...release,
    pricing,
    row('retired', ['eng'], 'release pricing retired'),
  ]);
  await ingest([...release, pricing]);

  String? bearerFor(String name) => switch (name) {
    'owner' => _gatewayToken,
    'engineering client' => _eng.token,
    'open client' => _open.token,
    'public client' => _none.token,
    _ => null,
  };
  Future<String> call(String name, {String query = 'release'}) =>
      read(name, readers[name]!, bearer: bearerFor(name), query: query);
  Map<String, dynamic> payload(String raw) => jsonDecode(raw) as Map<String, dynamic>;
  Map<String, dynamic> packet(String raw) => payload(raw)['packet'] as Map<String, dynamic>;
  Map<String, dynamic> candidateRef(Map<String, dynamic> candidate) => candidate['sourceRef'] as Map<String, dynamic>;
  Iterable<Map<String, dynamic>> sentEvidence(List<Map<String, dynamic>> candidates) =>
      candidates.map(candidateRef).where((ref) => ref['layer'] == 'evidence');
  Iterable<Map<String, dynamic>> citedEvidence(Map<String, dynamic> packet) =>
      (packet['sourceList'] as List).cast<Map<String, dynamic>>().where((ref) => ref['layer'] == 'evidence');
  Map<String, dynamic> attribution(String id) => {
    'layer': 'evidence',
    'role': 'evidence',
    'label': source,
    'locator': locator(id),
    'url': url(id),
    'author': author,
    'provenance': 'third-party',
  };

  Future<List<Map<String, dynamic>>> expectResearch(String name, List<String> visible) async {
    final before = syntheses.length;
    final raw = await call(name);
    final answer = packet(raw);
    final withheld = !toolless && visible.isNotEmpty;
    expect(answer.containsKey('withheldLayers'), withheld, reason: name);
    if (withheld) expect(answer['withheldLayers'], ['evidence'], reason: name);
    final expected = toolless ? visible.map(attribution) : const <Map<String, dynamic>>[];
    expect(citedEvidence(answer), unorderedEquals(expected), reason: '$name / packet');
    if (visible.isEmpty) {
      expect(payload(raw)['status'], 'no_sources_found', reason: name);
      expect(syntheses, hasLength(before), reason: name);
      return [];
    }
    expect(payload(raw)['status'], 'ok', reason: name);
    expect(syntheses, hasLength(before + 1), reason: name);
    expect(sentEvidence(syntheses.last), unorderedEquals(expected), reason: '$name / model input');
    return syntheses.last;
  }

  // The three entry points use the same live corpus but distinct authenticated readers.
  for (final (name, visible) in [
    ('owner', ['eng', 'sales', 'public', 'open']),
    ('engineering client', ['eng', 'public']),
    ('engineering', ['eng', 'public']),
  ]) {
    final candidates = await expectResearch(name, visible);
    final page = candidates.singleWhere((candidate) => candidateRef(candidate)['locator'] == 'wiki/eng.md');
    expect(candidateRef(page), {
      'layer': 'wiki',
      'locator': 'wiki/eng.md',
      'label': 'untrusted synthesized knowledge',
      'role': 'wiki',
    });
    expect(page['text'], contains(friday));
    if (toolless) {
      final evidence = candidates.singleWhere((candidate) => candidateRef(candidate)['locator'] == locator('eng'));
      expect(evidence['text'], moved);
    }
  }

  final beforeHidden = syntheses.length;
  final hidden = await call('engineering client', query: 'pricing');
  expect(hidden, await call('engineering client', query: 'quarterly-forecast'));
  expect(payload(hidden)['status'], 'no_sources_found');
  expect(payload(hidden)['metrics'], containsPair('sourcesCount', 0));
  expect(syntheses, hasLength(beforeHidden));
  final ownerPricing = await call('owner', query: 'pricing');
  if (toolless) {
    expect(sentEvidence(syntheses.last), [attribution('sales-price')]);
    expect(citedEvidence(packet(ownerPricing)), [attribution('sales-price')]);
  } else {
    expect(payload(ownerPricing)['status'], 'no_sources_found');
    expect(packet(ownerPricing)['withheldLayers'], ['evidence']);
    expect(syntheses, hasLength(beforeHidden));
  }

  await ingest([
    ...release,
    pricing,
    row('both', ['eng', 'sales'], 'release joint'),
  ]);
  const cells = {
    'owner': ['eng', 'sales', 'both', 'public', 'open'],
    'plain': ['eng', 'sales', 'both', 'public', 'open'],
    'engineering': ['eng', 'both', 'public'],
    'public-only': ['public'],
    'unresolved live': <String>[],
    'engineering client': ['eng', 'both', 'public'],
    'open client': ['eng', 'sales', 'both', 'public', 'open'],
    'public client': ['public'],
    'ghost client': <String>[],
    'engineering task': ['eng', 'both', 'public'],
    'plain task': ['eng', 'sales', 'both', 'public', 'open'],
    'unresolved task': <String>[],
  };
  expect(readers.keys, unorderedEquals(cells.keys));
  for (final MapEntry(key: name, value: expected) in cells.entries) {
    final candidates = await expectResearch(name, expected);
    if (name == 'engineering task') {
      expect(candidates.map(candidateRef).where((ref) => ref['layer'] == 'memory'), isEmpty);
    }
    final caller = readers[name]!;
    final identity = caller.identity()!;
    final resolver = LiveCitationSourceResolver(
      authority: authority,
      caller: McpCallerContext(
        authorityId: identity.authorityId,
        sourceEvent: 'test:research-citation',
        knowledgeScope: identity.knowledgeScope,
        deployment: identity.deployment,
        turn: caller.turn(),
      ),
      path: name == 'owner' ? 'knowledge_hub' : 'context_research',
    );
    for (final id in ['eng', 'sales', 'both', 'public', 'open', 'retired']) {
      final resolved = await resolver.resolve(
        SourceRef(layer: CitationLayer.evidence, locator: locator(id), label: id, role: 'evidence'),
      );
      expect(resolved?.toJson(), expected.contains(id) ? attribution(id) : isNull, reason: '$name / citation $id');
    }
  }

  final audit = await AuditLogReader(dataDir: config.server.dataDir).read(pageSize: 100);
  expect(
    audit.entries
        .where((entry) => entry.guard == 'KnowledgeReadAuthority')
        .map((entry) => (entry.reader, entry.principal, entry.tool, entry.decision)),
    unorderedEquals([
      ('channel:slack:group:C0GONE', mcpStewardPrincipal, 'context_research', 'deny'),
      ('mcp-client:ghost', 'mcp-client:ghost', 'context_research', 'deny'),
      ('channel:slack:group:C0GONE', mcpStewardPrincipal, 'context_research', 'deny'),
    ]),
  );

  await ingest([
    for (var i = 0; i < 30; i++) row('sales-$i', ['sales'], ('release ' * 40).trim()),
    for (var i = 0; i < 10; i++) row('eng-$i', ['eng'], ('release ' * (11 - i)).trim()),
    row('public', ['public'], 'release public'),
  ]);
  for (var i = 0; i < 30; i++) {
    File(p.join(workspace, 'wiki', 'volume-$i.md')).writeAsStringSync('---\ndomains: [eng]\n---\nrelease wiki $i');
  }
  for (final name in ['engineering', 'engineering task']) {
    final answer = packet(await call(name));
    final refs = syntheses.last.map(candidateRef).toList();
    final shared = refs.where((ref) => ref['layer'] == 'wiki' || ref['layer'] == 'kg');
    expect(shared, hasLength(name == 'engineering' ? 23 : 24), reason: name);
    if (toolless) {
      expect(sentEvidence(syntheses.last), [for (var i = 0; i < 8; i++) attribution('eng-$i')], reason: name);
      expect(refs.skip(24).map((ref) => ref['layer']), List.filled(8, 'evidence'), reason: name);
    } else {
      expect(sentEvidence(syntheses.last), isEmpty, reason: name);
      expect(answer['withheldLayers'], ['evidence'], reason: name);
    }
    if (name == 'engineering task') expect(refs.where((ref) => ref['layer'] == 'memory'), isEmpty);
  }
}
