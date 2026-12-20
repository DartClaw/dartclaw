part of 'knowledge_read_matrix_postgres_live_test.dart';

Future<Uri> _proveSourceLinks({
  required DartclawRuntime runtime,
  required DartclawConfig config,
  required TemporalKnowledgeGraphService graph,
  required Map<String, int> ids,
  required String owner,
  required String client,
  required String channel,
}) async {
  const channelReader = 'channel:slack:group:C0ENG';
  const clientReader = 'mcp-client:eng-ide';
  final live = runtime.server!.handler;
  final expectedAudits = <(String?, String)>[];
  final missingToken = await live(
    Request('GET', Uri.parse('http://localhost$sourceLinkPath'), headers: {'host': 'localhost'}),
  );
  expect(missingToken.statusCode, 404);
  final refusalBody = await missingToken.readAsString();
  expect(refusalBody, contains('This source is no longer available.'));

  Future<bool> open(Handler handler, Uri url, {String? auditReader, required bool visible}) async {
    final response = await handler(Request('GET', url, headers: {'host': 'localhost'}));
    expect(response.headers, isNot(contains('set-cookie')));
    final page = await response.readAsString();
    if (visible) {
      expect(response.statusCode, 200, reason: auditReader);
      expect(page, contains('Read-only source'), reason: auditReader);
    } else {
      expect(response.statusCode, 404, reason: auditReader);
      expect(page, refusalBody, reason: auditReader);
    }
    expectedAudits.add((auditReader, visible ? 'allow' : 'deny'));
    return response.statusCode == 200;
  }

  void writePage(String name, String labels) =>
      File(p.join(config.workspaceDir, 'wiki', '$name.md'))
          .writeAsStringSync('---\ndomains: $labels\n---\n# release $name\n\nWiki $name.');
  final minted = <(SourceLinkTarget, Uri)>[];
  for (final (reader, raw, labels) in [
    ('owner', owner, ['eng', 'sales']),
    (clientReader, client, ['eng']),
    (channelReader, channel, ['eng']),
  ]) {
    final result = jsonDecode(raw) as Map<String, dynamic>;
    expect(result['status'], 'ok');
    final packet = result['packet'] as Map<String, dynamic>;
    final sources = (packet['sourceList'] as List).cast<Map<String, dynamic>>();
    final urls = [
      for (final ref in sources)
        if (ref['url'] case final String url) Uri.parse(url),
    ];
    final targets = [for (final url in urls) validateSourceLinkToken(url.queryParameters['t']!, key: _gatewayToken)!];
    expect(
      targets,
      unorderedEquals([
        for (final label in labels) (layer: 'wiki', locator: 'wiki/$label.md', reader: reader),
        for (final label in labels) (layer: 'kg', locator: '${ids[label]}', reader: reader),
      ]),
    );
    for (final (index, target) in targets.indexed) {
      expect(await open(live, urls[index], auditReader: reader, visible: true), isTrue);
      minted.add((target, urls[index]));
    }
  }

  writePage('eng', '[sales]');
  for (final (target, url) in minted) {
    final visible = target.reader == 'owner' || target.locator != 'wiki/eng.md';
    expect(await open(live, url, auditReader: target.reader, visible: visible), visible);
  }
  writePage('eng', '[eng]');

  final edited = config.copyWith(
    gateway: const GatewayConfig(token: _gatewayToken),
    channels: const ChannelConfig(
      channelConfigs: {
        'slack': {'enabled': true},
      },
    ),
  );
  runtime.configNotifier.reload(edited);
  expect(runtime.configNotifier.restartRequiredSections, containsAll(['gateway', 'channels']));

  Uri link(String layer, String locator, String? reader) {
    final String token;
    if (reader == null) {
      final payload = base64Url
          .encode(
            utf8.encode(jsonEncode({'layer': layer, 'locator': locator, 'iat': DateTime.now().millisecondsSinceEpoch})),
          )
          .replaceAll('=', '');
      token = '$payload.${hmacSign('source-link\u0000$payload', _gatewayToken)}';
    } else {
      token = createSourceLinkToken(layer: layer, locator: locator, reader: reader, key: _gatewayToken);
    }
    return Uri.parse('http://localhost$sourceLinkPath?t=$token');
  }

  final restartLinks = [
    (channelReader, link('wiki', 'wiki/eng.md', channelReader)),
    (clientReader, link('wiki', 'wiki/eng.md', clientReader)),
    ('channel:slack:dm:U0ANA', link('wiki', 'wiki/sales.md', 'channel:slack:dm:U0ANA')),
  ];
  for (final (reader, url) in restartLinks) {
    expect(await open(live, url, auditReader: reader, visible: true), isTrue);
  }

  Handler restarted({GroupConfigResolver? rows}) {
    final authority = KnowledgeReadAuthority(
      kg: graph,
      mcpClients: edited.gateway.mcpClients,
      wiki: WikiSearchSource(workspaceDir: config.workspaceDir),
      allowlistRows: rows,
      auditLogger: GuardAuditLogger(dataDir: config.server.dataDir),
    );
    final router = webRoutes(
      runtime.sessionService,
      runtime.messageService,
      gatewayToken: _gatewayToken,
      config: edited,
      dataDir: config.server.dataDir,
      knowledgeReadAuthorityGetter: () => authority,
    );
    return const Pipeline()
        .addMiddleware(
          authMiddleware(
            tokenService: TokenService(token: _gatewayToken),
            gatewayToken: _gatewayToken,
          ),
        )
        .addHandler(router.call);
  }

  final unfiltered = restarted();
  for (final (reader, url) in restartLinks) {
    expect(await open(unfiltered, url, auditReader: reader, visible: false), isFalse);
  }
  final sales = restarted(
    rows: GroupConfigResolver.fromChannelEntries({
      ChannelType.slack: [
        GroupEntry(id: 'C0ENG', domains: _labels(['sales'])),
      ],
    }),
  );
  expect(await open(sales, restartLinks.first.$2, auditReader: channelReader, visible: false), isFalse);
  expect(
    await open(sales, link('wiki', 'wiki/sales.md', channelReader), auditReader: channelReader, visible: true),
    isTrue,
  );

  for (final (name, labels) in [
    ('eng-sales', ['eng', 'sales']),
    ('public', ['public']),
    ('open', <String>[]),
  ]) {
    writePage(name, '$labels');
    ids[name] = await _add(graph, 'release', name, labels);
  }
  const all = ['eng', 'sales', 'eng-sales', 'public', 'open'];
  for (final (handler, reader, visible) in [
    (live, 'owner', all),
    (live, 'mcp-client:ide', all),
    (live, clientReader, ['eng', 'eng-sales', 'public']),
    (live, 'mcp-client:none', ['public']),
    (live, channelReader, ['eng', 'eng-sales', 'public']),
    (live, 'channel:slack:dm:U0ANA', all),
    (live, null, ['public']),
    (unfiltered, null, all),
  ]) {
    final pages = <String>[];
    final facts = <String>[];
    for (final label in all) {
      if (await open(
        handler,
        link('wiki', 'wiki/$label.md', reader),
        auditReader: reader,
        visible: visible.contains(label),
      )) {
        pages.add(label);
      }
      if (await open(
        handler,
        link('kg', '${ids[label]}', reader),
        auditReader: reader,
        visible: visible.contains(label),
      )) {
        facts.add(label);
      }
    }
    expect(pages, visible, reason: reader);
    expect(facts, visible, reason: reader);
  }

  final wikiMissing = await live(
    Request(
      'GET',
      Uri.parse('http://localhost/knowledge/wiki/wiki/absent.md'),
      headers: {'host': 'localhost', 'authorization': 'Bearer $_gatewayToken'},
    ),
  );
  expect(wikiMissing.statusCode, 404);
  expect(await wikiMissing.readAsString(), contains('Wiki source not found'));

  final audit = await AuditLogReader(dataDir: config.server.dataDir).read(pageSize: 200);
  final sourceOpens = audit.entries.where((entry) => entry.tool == 'source_link').toList();
  expect(sourceOpens.map((entry) => (entry.reader, entry.decision)), unorderedEquals(expectedAudits));
  for (final entry in sourceOpens) {
    expect((entry.guard, entry.hook, entry.principal), ('KnowledgeReadAuthority', 'knowledge_read', null));
  }
  return minted.singleWhere((link) => link.$1.reader == clientReader && link.$1.layer == 'kg').$2;
}

Future<void> _proveSourceLinkReaderRemoval(
  Future<DartclawRuntime> Function(DartclawConfig, DatabaseBackend) build,
  DartclawConfig config,
  String namespace,
  Uri source,
) async {
  final reopened = await PostgresBackend.open(
    dsn: Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!,
    namespace: namespace,
    poolSize: 3,
  );
  final restarted = await build(config.copyWith(gateway: const GatewayConfig(token: _gatewayToken)), reopened);
  try {
    final link = await restarted.server!.handler(Request('GET', source, headers: {'host': 'localhost'}));
    expect(link.statusCode, 404);
    expect(await link.readAsString(), contains('This source is no longer available.'));
  } finally {
    await restarted.shutdown();
  }
}
