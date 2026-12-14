import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_inbox_read_service.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/mcp/context_engine_profile.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const _owner = McpCallerContext(authorityId: mcpStewardPrincipal, sourceEvent: 'test', deployment: true);

McpCallerContext _client(String name) => McpCallerContext(
  authorityId: mcpClientPrincipal(name),
  sourceEvent: 'test',
  knowledgeScope: McpKnowledgeScope.sharedOnly,
);

McpCallerContext _channel(ChannelType channel, AllowlistKind kind, String id, {bool delegated = false}) =>
    McpCallerContext(
      authorityId: 'test:agent',
      sourceEvent: 'test',
      turn: TurnProvenance.channel(
        channelType: channel,
        sessionKey: 'test',
        admittingRow: AllowlistRowRef(channel, kind, id),
        delegated: delegated,
      ),
    );

void main() {
  late KnowledgeReadAuthority authority;
  late GuardAuditLogger logger;
  late InMemoryTemporalKnowledgeGraphService graph;
  late Directory workspace;

  setUp(() async {
    final dir = Directory.systemTemp.createTempSync('knowledge_read_audit_');
    addTearDown(() => dir.deleteSync(recursive: true));
    workspace = dir;
    logger = GuardAuditLogger(dataDir: dir.path);
    graph = InMemoryTemporalKnowledgeGraphService();
    for (final labels in [
      ['eng'],
      ['sales'],
      ['eng', 'sales'],
      ['public'],
      <String>[],
    ]) {
      await graph.addFact(
        entity: 'release',
        predicate: 'status',
        value: labels.isEmpty ? 'unlabelled' : labels.join('-'),
        validFrom: '2026-01-01',
        source: 'test',
        domains: DomainLabels.parse(labels, field: 'domains'),
      );
    }
    authority = KnowledgeReadAuthority(
      kg: graph,
      mcpClients: [
        const McpClientConfig(name: 'open', tokenReference: 'OPEN', token: 'open'),
        McpClientConfig(
          name: 'eng',
          tokenReference: 'ENG',
          token: 'eng',
          domains: DomainLabels.parse(['eng'], field: 'domains'),
        ),
        const McpClientConfig(name: 'none', tokenReference: 'NONE', token: 'none', domains: DomainLabels.empty),
      ],
      auditLogger: logger,
      wiki: WikiSearchSource(workspaceDir: workspace.path),
      inbox: KnowledgeInboxReadService(workspaceDir: workspace.path),
      allowlistRows: GroupConfigResolver.fromChannelEntries(
        {
          ChannelType.slack: [
            GroupEntry(
              id: 'C0ENG',
              domains: DomainLabels.parse(['eng'], field: 'domains'),
            ),
          ],
          ChannelType.signal: const [GroupEntry(id: 'grp-1')],
        },
        dms: {
          ChannelType.slack: const [GroupEntry(id: 'U0ANA')],
          ChannelType.whatsapp: const [GroupEntry(id: '+46700000001', domains: DomainLabels.empty)],
          ChannelType.googlechat: [
            GroupEntry(
              id: 'users/7',
              domains: DomainLabels.parse(['sales'], field: 'domains'),
            ),
          ],
        },
      ),
    );
  });

  test('evidence reads reuse the label scope without auditing refused memory calls', () async {
    final backend = _EvidenceQueryBackend();
    final reads = KnowledgeReadAuthority(
      kg: graph,
      mcpClients: const [],
      auditLogger: logger,
      allowlistRows: GroupConfigResolver.fromChannelEntries({
        ChannelType.slack: [
          GroupEntry(
            id: 'C0ENG',
            domains: DomainLabels.parse(['eng'], field: 'domains'),
          ),
        ],
      }),
      evidence: EvidenceStore(backend),
    );
    final filtered = _channel(ChannelType.slack, AllowlistKind.group, 'C0ENG');
    final gone = _channel(ChannelType.slack, AllowlistKind.group, 'C0GONE', delegated: true);
    Future<EvidenceRecord?> read(McpCallerContext caller, String id) =>
        reads.readEvidence(caller, 'memory_read', 'evidence:git%3Arepo:$id');
    expect((await read(filtered, 'engineering'))?.body, 'engineering text');
    expect((await read(filtered, 'public'))?.author, 'Kim');
    for (final id in ['sales', 'unlabelled', 'tombstoned', 'unknown']) {
      expect(await read(filtered, id), isNull, reason: id);
    }
    expect(backend.parameters.every((params) => params.last == '{"eng","public"}'), isTrue);
    for (final id in ['engineering', 'public', 'sales', 'unlabelled']) {
      expect((await read(_owner, id))?.body, '$id text');
    }
    expect(await read(_owner, 'tombstoned'), isNull);

    final before = backend.parameters.length;
    final search = ComposedSearchBackend(
      personal: LexicalSearchBackend(index: InMemoryFullTextIndex()),
      evidence: (query, {required limit, anyLabelOf, diagnostics}) => throw StateError('unresolved reader searched'),
    );
    expect(
      await reads.searchMemory(
        caller: gone,
        tool: 'memory_search',
        backend: search,
        query: 'release',
        limit: 5,
        userId: 'owner',
      ),
      isEmpty,
    );
    expect(await read(gone, 'public'), isNull);
    expect(backend.parameters, hasLength(before));
    expect(File(logger.auditFilePath).existsSync(), isFalse);
  });

  test('memory reads share the channel label rule and leave refusal auditing to the memory gate', () async {
    final wikiDir = Directory(p.join(workspace.path, 'wiki'))..createSync();
    void writePage(String name, String? labels, {String? text}) {
      final fields = labels == null ? '' : 'domains: $labels\n';
      File(p.join(wikiDir.path, '$name.md'))
          .writeAsStringSync('---\nprovenance: human-authored\n$fields---\n${text ?? 'release $name'}');
    }

    for (var index = 0; index < 30; index++) {
      writePage('00-sales-${index.toString().padLeft(2, '0')}', '[sales]', text: 'release status');
    }
    for (final (name, labels) in [
      ('eng', '[eng]'),
      ('eng-2', '[eng]'),
      ('eng-3', '[eng]'),
      ('eng-4', '[eng]'),
      ('eng-sales', '[eng, sales]'),
      ('sales', '[sales]'),
      ('public', '[public]'),
      ('open', null),
      ('bad-type', 'eng'),
      ('bad-label', '[Sales!]'),
    ]) {
      writePage(name, labels);
    }
    File(p.join(wikiDir.path, 'unreadable.md')).writeAsBytesSync([0xff]);
    for (final folder in ['inbox', 'processed']) {
      final directory = Directory(p.join(workspace.path, folder))..createSync();
      File(p.join(directory.path, 'notes.md')).writeAsStringSync('$folder release notes');
    }
    File(p.join(workspace.path, 'processed', 'unreadable.md')).writeAsBytesSync([0xff]);

    final backend = ComposedSearchBackend(
      personal: LexicalSearchBackend(index: InMemoryFullTextIndex()),
      wiki: WikiSearchSource(workspaceDir: workspace.path),
    );
    final eng = _channel(ChannelType.slack, AllowlistKind.group, 'C0ENG');
    final publicOnly = _channel(ChannelType.whatsapp, AllowlistKind.dm, '+46700000001');
    final plain = _channel(ChannelType.signal, AllowlistKind.group, 'grp-1');
    final gone = _channel(ChannelType.slack, AllowlistKind.group, 'C0GONE', delegated: true);
    const unfilteredSearch = [
      'wiki/00-sales-00.md',
      'wiki/00-sales-01.md',
      'wiki/00-sales-02.md',
      'wiki/00-sales-03.md',
      'wiki/00-sales-04.md',
    ];
    const unfilteredPages = ['eng', 'open', 'public', 'sales'];
    const unfilteredFacts = ['eng', 'sales', 'eng-sales', 'public', 'unlabelled'];
    for (final (caller, searchPages, readablePages, readableFacts, unfiltered) in [
      (
        eng,
        ['wiki/eng-2.md', 'wiki/eng-3.md', 'wiki/eng-4.md', 'wiki/eng-sales.md', 'wiki/eng.md'],
        ['eng', 'public'],
        ['eng', 'eng-sales', 'public'],
        false,
      ),
      (publicOnly, ['wiki/public.md'], ['public'], ['public'], false),
      (_owner, unfilteredSearch, unfilteredPages, unfilteredFacts, true),
      (plain, unfilteredSearch, unfilteredPages, unfilteredFacts, true),
      (gone, <String>[], <String>[], <String>[], false),
    ]) {
      final results = await authority.searchMemory(
        caller: caller,
        tool: 'memory_search',
        backend: backend,
        query: 'release status',
        limit: 5,
        userId: 'owner',
      );
      expect(results.map((result) => result.locator), searchPages);
      if (identical(caller, gone)) {
        expect(results.degradations, isEmpty);
      } else {
        final degradation = results.degradations.single;
        expect(degradation.reason, 'readFailure');
        expect(degradation.limit, MemoryResourceLimits.recursiveBodyBytes);
        expect(degradation.omittedCount, 1);
        expect(degradation.locator, unfiltered ? 'wiki/unreadable.md' : null);
      }
      for (final page in ['eng', 'open', 'public', 'sales', 'missing']) {
        final locator = 'wiki/$page.md';
        final result = await authority.resolveWikiPage(caller: caller, tool: 'memory_read', locator: locator);
        expect(result?.text, readablePages.contains(page) ? 'release $page' : null, reason: locator);
      }
      final facts = await graph.query(entity: 'release');
      final factValues = <String>[];
      for (final fact in facts) {
        final found = await authority.factById(caller: caller, tool: 'memory_read', id: fact.id);
        if (found != null) factValues.add(found.value);
      }
      expect(factValues, unorderedEquals(readableFacts));
      for (final folder in ['inbox', 'processed']) {
        final result = await authority.readInboxFile(caller: caller, tool: 'memory_read', locator: '$folder/notes.md');
        expect(result, unfiltered ? '$folder release notes' : null);
      }
    }
    expect(await authority.readInboxFile(caller: eng, tool: 'memory_read', locator: 'processed/unreadable.md'), isNull);
    await expectLater(
      authority.readInboxFile(caller: _owner, tool: 'memory_read', locator: 'processed/unreadable.md'),
      throwsA(isA<FormatException>()),
    );
    expect(File(logger.auditFilePath).existsSync(), isFalse);
  });

  test('resolves the owner and loaded client by their stable reader ids', () {
    expect(authority.readerFor(_owner)?.id, 'owner');
    expect(authority.readerFor(_client('eng'))?.id, 'mcp-client:eng');
    expect(authority.readerFor(_client('ghost')), isNull);
  });

  test('channel readers use the row kind and configured labels', () async {
    for (final (caller, id, expected) in [
      (
        _channel(ChannelType.slack, AllowlistKind.group, 'C0ENG'),
        'channel:slack:group:C0ENG',
        ['eng', 'eng-sales', 'public'],
      ),
      (
        _channel(ChannelType.whatsapp, AllowlistKind.dm, '+46700000001'),
        'channel:whatsapp:dm:+46700000001',
        ['public'],
      ),
      (
        _channel(ChannelType.signal, AllowlistKind.group, 'grp-1'),
        'channel:signal:group:grp-1',
        ['eng', 'sales', 'eng-sales', 'public', 'unlabelled'],
      ),
      (
        _channel(ChannelType.googlechat, AllowlistKind.dm, 'users/7'),
        'channel:googlechat:dm:users/7',
        ['sales', 'eng-sales', 'public'],
      ),
    ]) {
      expect(authority.readerFor(caller)?.id, id);
      expect(
        (await authority.query(caller: caller, tool: 'kg_query', entity: 'release')).map((fact) => fact.value),
        unorderedEquals(expected),
        reason: id,
      );
      expect(
        (await authority.timeline(caller: caller, tool: 'kg_timeline', entity: 'release')).map((fact) => fact.value),
        unorderedEquals(expected),
        reason: id,
      );
    }
  });

  test('an unloaded row has no graph results and is audited once with its own reader id', () async {
    final gone = _channel(ChannelType.slack, AllowlistKind.group, 'C0GONE');
    expect(authority.readerFor(gone), isNull);
    expect(await authority.query(caller: gone, tool: 'kg_query', entity: 'release'), isEmpty);
    final audit = AuditEntry.fromJson(
      jsonDecode(File(logger.auditFilePath).readAsLinesSync().single) as Map<String, dynamic>,
    );
    expect(audit.reader, 'channel:slack:group:C0GONE');
    expect(audit.decision, 'deny');
    expect(audit.principal, gone.authorityId);
    expect(audit.tool, 'kg_query');
  });

  test('authentic client identity outranks channel provenance and an unadmitted turn reads as owner', () {
    final turn = _channel(ChannelType.slack, AllowlistKind.group, 'C0ENG').turn;
    expect(
      authority
          .readerFor(McpCallerContext(authorityId: mcpClientPrincipal('eng'), sourceEvent: 'test', turn: turn))
          ?.id,
      'mcp-client:eng',
    );
    expect(
      authority
          .readerFor(const McpCallerContext(authorityId: 'local', sourceEvent: 'test', turn: TurnProvenance.web()))
          ?.id,
      'owner',
    );
    expect(
      authority
          .readerFor(
            McpCallerContext(
              authorityId: 'local',
              sourceEvent: 'test',
              turn: TurnProvenance.channel(channelType: ChannelType.slack, sessionKey: 'open'),
            ),
          )
          ?.id,
      'owner',
    );
  });

  test('write restriction names filtered and unloaded rows only', () {
    for (final (caller, expected) in [
      (_channel(ChannelType.slack, AllowlistKind.group, 'C0ENG'), 'channel:slack:group:C0ENG'),
      (_channel(ChannelType.whatsapp, AllowlistKind.dm, '+46700000001'), 'channel:whatsapp:dm:+46700000001'),
      (_channel(ChannelType.slack, AllowlistKind.group, 'C0GONE'), 'channel:slack:group:C0GONE'),
      (_channel(ChannelType.signal, AllowlistKind.group, 'grp-1'), null),
    ]) {
      expect(authority.restrictedReaderFor(caller.turn)?.id, expected);
    }
    expect(authority.restrictedReaderFor(const TurnProvenance.web()), isNull);
    expect(authority.restrictedReaderFor(null), isNull);
    expect(File(logger.auditFilePath).existsSync(), isFalse);
  });

  test('delegated readers keep the channel row and the lookup itself does not audit', () async {
    final eng = _channel(ChannelType.slack, AllowlistKind.group, 'C0ENG', delegated: true);
    final plain = _channel(ChannelType.signal, AllowlistKind.group, 'grp-1', delegated: true);
    final missing = _channel(ChannelType.slack, AllowlistKind.group, 'C0GONE', delegated: true);
    for (final (caller, reader, restriction) in [
      (eng, 'channel:slack:group:C0ENG', 'channel:slack:group:C0ENG'),
      (plain, 'channel:signal:group:grp-1', null),
      (missing, null, 'channel:slack:group:C0GONE'),
    ]) {
      expect(authority.readerForTurn(caller.turn)?.id, reader);
      expect(authority.readerFor(caller)?.id, reader);
      expect(authority.restrictedReaderFor(caller.turn)?.id, restriction);
    }
    for (final turn in [
      null,
      const TurnProvenance.web(),
      const TurnProvenance.cron(jobId: 'scheduled'),
      TurnProvenance.channel(channelType: ChannelType.slack, sessionKey: 'open', delegated: true),
    ]) {
      expect(authority.readerForTurn(turn)?.id, 'owner');
      expect(authority.restrictedReaderFor(turn), isNull);
    }
    expect(File(logger.auditFilePath).existsSync(), isFalse);

    for (final (caller, expected) in [
      (eng, ['eng', 'eng-sales', 'public']),
      (plain, ['eng', 'sales', 'eng-sales', 'public', 'unlabelled']),
      (missing, <String>[]),
    ]) {
      final facts = await authority.query(caller: caller, tool: 'kg_query', entity: 'release');
      expect(facts.map((fact) => fact.value), unorderedEquals(expected));
    }
    final audit = AuditEntry.fromJson(
      jsonDecode(File(logger.auditFilePath).readAsLinesSync().single) as Map<String, dynamic>,
    );
    expect(
      (audit.decision, audit.reader, audit.principal, audit.tool),
      ('deny', 'channel:slack:group:C0GONE', missing.authorityId, 'kg_query'),
    );
  });

  test('refused owner memory is audited once with the delegated reader and caller', () async {
    final eng = _channel(ChannelType.slack, AllowlistKind.group, 'C0ENG', delegated: true);
    final plain = _channel(ChannelType.signal, AllowlistKind.group, 'grp-1', delegated: true);
    final missing = _channel(ChannelType.slack, AllowlistKind.group, 'C0GONE', delegated: true);
    for (final (caller, principal) in [(eng, 'agent:helper'), (plain, 'owner'), (_owner, 'owner')]) {
      expect(await authority.refuseOwnerMemory(caller, memoryPrincipal: principal, tool: 'memory_read'), isNull);
    }
    expect(File(logger.auditFilePath).existsSync(), isFalse);

    final expected = [(eng, 'channel:slack:group:C0ENG'), (missing, 'channel:slack:group:C0GONE')];
    for (final (caller, reader) in expected) {
      final refusal = await authority.refuseOwnerMemory(caller, memoryPrincipal: 'owner', tool: 'memory_read');
      expect(refusal?.id, reader);
    }
    final entries = File(logger.auditFilePath).readAsLinesSync().map((line) {
      return AuditEntry.fromJson(jsonDecode(line) as Map<String, dynamic>);
    });
    expect(entries.map((entry) => (entry.decision, entry.reader, entry.principal, entry.tool)), [
      for (final (caller, reader) in expected) ('deny', reader, caller.authorityId, 'memory_read'),
    ]);
  });

  group('source link reads', () {
    const pages = ['eng', 'sales', 'eng-sales', 'public', 'unlabelled'];
    final labels = [
      ['eng'],
      ['sales'],
      ['eng', 'sales'],
      ['public'],
      <String>[],
    ];

    File page(String name) => File(p.join(workspace.path, 'wiki', '$name.md'));

    setUp(() {
      Directory(p.join(workspace.path, 'wiki')).createSync();
      for (final (index, name) in pages.indexed) {
        page(name).writeAsStringSync('---\ndomains: ${labels[index]}\n---\n# $name\n\nExact page $name');
      }
      page('unreadable').writeAsBytesSync([0xff]);
    });

    Future<SourceLinkRecord?> open(String layer, String locator, String? reader) =>
        authority.openSourceLink((layer: layer, locator: locator, reader: reader));

    test('every source link opens only the page or fact its loaded reader admits', () async {
      final facts = await graph.timeline(entity: 'release');
      for (final (reader, expected) in [
        ('owner', pages),
        ('mcp-client:open', pages),
        ('mcp-client:eng', ['eng', 'eng-sales', 'public']),
        ('mcp-client:none', ['public']),
        ('channel:slack:group:C0ENG', ['eng', 'eng-sales', 'public']),
        ('channel:slack:dm:U0ANA', pages),
      ]) {
        final foundPages = [
          for (final name in pages)
            if (await open('wiki', 'wiki/$name.md', reader) case WikiSourceLinkRecord(:final markdown)) markdown,
        ];
        expect(foundPages, [for (final name in expected) page(name).readAsStringSync()], reason: reader);
        final foundFacts = [
          for (final fact in facts)
            if (await open('kg', '${fact.id}', reader) case FactSourceLinkRecord(fact: final record)) record.value,
        ];
        expect(foundFacts, unorderedEquals(expected), reason: reader);
      }
    });

    test('legacy links use public-only while any loaded client or row has domains', () async {
      final publicFact = (await graph.timeline(entity: 'release')).singleWhere((fact) => fact.value == 'public');
      final engFact = (await graph.timeline(entity: 'release')).singleWhere((fact) => fact.value == 'eng');
      for (final (clients, rows, expected) in [
        (<McpClientConfig>[], null, pages),
        (
          <McpClientConfig>[],
          GroupConfigResolver.fromChannelEntries(
            const {},
            dms: {
              ChannelType.slack: const [GroupEntry(id: 'U0ANA', domains: DomainLabels.empty)],
            },
          ),
          ['public'],
        ),
        (
          <McpClientConfig>[],
          GroupConfigResolver.fromChannelEntries({
            ChannelType.slack: const [GroupEntry(id: 'C0ENG', domains: DomainLabels.empty)],
          }),
          ['public'],
        ),
        (
          const [McpClientConfig(name: 'none', tokenReference: 'NONE', token: 'none', domains: DomainLabels.empty)],
          null,
          ['public'],
        ),
      ]) {
        final reads = KnowledgeReadAuthority(
          kg: graph,
          mcpClients: clients,
          allowlistRows: rows,
          wiki: WikiSearchSource(workspaceDir: workspace.path),
        );
        expect(reads.hasFilteredReader, expected.length == 1);
        expect([
          for (final name in pages)
            if (await reads.openSourceLink((layer: 'wiki', locator: 'wiki/$name.md', reader: null)) != null) name,
        ], expected);
        expect(
          await reads.openSourceLink((layer: 'kg', locator: '${publicFact.id}', reader: null)),
          isA<FactSourceLinkRecord>(),
        );
        expect(
          await reads.openSourceLink((layer: 'kg', locator: '${engFact.id}', reader: null)),
          expected.length == 1 ? isNull : isA<FactSourceLinkRecord>(),
        );
      }
    });

    test('unresolved readers cannot reach the graph store', () async {
      final backend = await openPreparedTaskBackend();
      addTearDown(backend.close);
      final reads = KnowledgeReadAuthority(kg: _UnavailableGraph(backend), mcpClients: const []);
      for (final reader in ['mcp-client:ghost', 'channel:slack:group:C0GONE', 'future-reader']) {
        expect(await reads.openSourceLink((layer: 'kg', locator: '42', reader: reader)), isNull);
      }
    });

    test('opens recheck labels and audit exactly once without exposing labels or an opener', () async {
      expect(await open('wiki', 'wiki/eng.md', 'mcp-client:eng'), isA<WikiSourceLinkRecord>());
      page('eng').writeAsStringSync('---\ndomains: [sales]\n---\n# Eng\n\nRelabelled');
      expect(await open('wiki', 'wiki/eng.md', 'mcp-client:eng'), isNull);
      expect(await open('wiki', 'wiki/unreadable.md', 'mcp-client:eng'), isNull);
      expect(await open('wiki', 'wiki/eng.md', 'mcp-client:ghost'), isNull);
      expect(await open('wiki', 'wiki/eng.md', 'channel:slack:group:C0GONE'), isNull);
      expect(await open('wiki', 'wiki/eng.md', 'future-reader'), isNull);
      expect(await open('wiki', 'wiki/public.md', null), isA<WikiSourceLinkRecord>());
      final audits = File(logger.auditFilePath)
          .readAsLinesSync()
          .map((line) => jsonDecode(line) as Map<String, dynamic>)
          .toList();
      expect(audits.map((entry) => (entry['reader'], entry['decision'])), [
        ('mcp-client:eng', 'allow'),
        ('mcp-client:eng', 'deny'),
        ('mcp-client:eng', 'deny'),
        ('mcp-client:ghost', 'deny'),
        ('channel:slack:group:C0GONE', 'deny'),
        ('future-reader', 'deny'),
        (null, 'allow'),
      ]);
      for (final entry in audits) {
        expect(
          (entry['guard'], entry['hook'], entry['tool']),
          ('KnowledgeReadAuthority', 'knowledge_read', 'source_link'),
        );
        expect(entry, isNot(contains('principal')));
        expect(entry['reason'], isNot(contains('sales')));
      }
      expect(audits.last, isNot(contains('reader')));
      expect(audits[3]['reason'], isNot(audits[1]['reason']));
    });
  });

  group('research candidates', () {
    const scopedPages = ['eng-2', 'eng-3', 'eng-4', 'eng-public', 'eng-sales', 'eng'];
    final unfilteredPages = [
      for (var i = 0; i < 30; i++) 'a-sales-${i.toString().padLeft(2, '0')}',
      'bad-type',
      ...scopedPages,
      'open',
    ];
    final eng = _channel(ChannelType.slack, AllowlistKind.group, 'C0ENG');
    final publicOnly = _channel(ChannelType.whatsapp, AllowlistKind.dm, '+46700000001');
    final plain = _channel(ChannelType.signal, AllowlistKind.group, 'grp-1');
    final delegated = _channel(ChannelType.slack, AllowlistKind.group, 'C0ENG', delegated: true);
    final unknown = _channel(ChannelType.slack, AllowlistKind.group, 'C0GONE');
    final unknownDelegate = _channel(ChannelType.slack, AllowlistKind.group, 'C0GONE', delegated: true);

    setUp(() {
      final wiki = Directory(p.join(workspace.path, 'wiki'))..createSync();
      void writePage(String name, String labels, String body) =>
          File(p.join(wiki.path, '$name.md')).writeAsStringSync('---\nprovenance: human-authored\n$labels---\n$body');
      for (var i = 0; i < 30; i++) {
        writePage('a-sales-${i.toString().padLeft(2, '0')}', 'domains: [sales]\n', 'release release release sales');
      }
      for (final (name, labels) in [
        ('eng', 'domains: [eng]\n'),
        ('eng-2', 'domains: [eng]\n'),
        ('eng-3', 'domains: [eng]\n'),
        ('eng-4', 'domains: [eng]\n'),
        ('eng-sales', 'domains: [eng, sales]\n'),
        ('eng-public', 'domains: [public]\n'),
        ('open', ''),
        ('bad-type', 'domains: eng\n'),
      ]) {
        writePage(name, labels, 'release information');
      }
    });

    Future<KnowledgeResearchCandidates> read(KnowledgeReadAuthority reads, McpCallerContext caller) =>
        reads.researchCandidates(
          caller,
          'context_research',
          query: 'release',
          entities: const ['release', 'absent', 'missing'],
          excerptRunes: 2000,
          evidenceLimit: 8,
        );

    test('evidence research passes the same admitted labels and its own limit to the bound search', () async {
      final searches = <(String, int, List<String>?)>[];
      final reads = KnowledgeReadAuthority(
        kg: graph,
        mcpClients: const [McpClientConfig(name: 'open', tokenReference: 'OPEN', token: 'open')],
        auditLogger: logger,
        wiki: WikiSearchSource(workspaceDir: workspace.path),
        allowlistRows: GroupConfigResolver.fromChannelEntries(
          {
            ChannelType.slack: [
              GroupEntry(
                id: 'C0ENG',
                domains: DomainLabels.parse(['eng'], field: 'domains'),
              ),
            ],
            ChannelType.signal: const [GroupEntry(id: 'grp-1')],
          },
          dms: {
            ChannelType.whatsapp: const [GroupEntry(id: '+46700000001', domains: DomainLabels.empty)],
          },
        ),
        evidenceSearch: (query, {required limit, anyLabelOf, diagnostics}) async {
          searches.add((query, limit, anyLabelOf?.values));
          return [
            SearchResult(
              id: 'evidence:git%3Adartclaw:123',
              chunk: 'release runs on Tuesdays',
              chunkIndex: 0,
              metadata: const {'url': 'https://example.com/c/1', 'author': 'kim'},
              timestamp: DateTime.utc(2026),
              score: 1,
            ),
          ];
        },
      );
      for (final (caller, labels) in [
        (eng, ['eng', 'public']),
        (delegated, ['eng', 'public']),
        (publicOnly, ['public']),
        (_owner, null),
        (plain, null),
        (_client('open'), null),
      ]) {
        final result = await read(reads, caller);
        final hit = result.evidence.single;
        expect(
          (hit.source, hit.role, hit.provenance, hit.url, hit.author),
          ('git:dartclaw', 'evidence', 'third-party', 'https://example.com/c/1', 'kim'),
        );
        expect(result.evidenceDegraded, isFalse);
        expect(searches.last.$1, 'release');
        expect(searches.last.$2, 8);
        expect(searches.last.$3, labels);
      }
      expect(searches, hasLength(6));
      final denied = [
        (_client('ghost'), 'mcp-client:ghost'),
        (unknown, 'channel:slack:group:C0GONE'),
        (unknownDelegate, 'channel:slack:group:C0GONE'),
      ];
      for (final (caller, _) in denied) {
        final result = await read(reads, caller);
        expect(result.evidence, isEmpty);
        expect(result.reader, isNull);
      }
      expect(searches, hasLength(6));
      final entries = File(logger.auditFilePath)
          .readAsLinesSync()
          .map((line) => AuditEntry.fromJson(jsonDecode(line) as Map<String, dynamic>));
      expect(entries.map((entry) => (entry.reader, entry.principal, entry.tool, entry.decision)), [
        for (final (caller, reader) in denied) (reader, caller.authorityId, 'context_research', 'deny'),
      ]);
    });

    test('evidence failure leaves the wiki and graph available at the research boundary', () async {
      final result = await read(
        KnowledgeReadAuthority(
          kg: graph,
          mcpClients: const [],
          wiki: WikiSearchSource(workspaceDir: workspace.path),
          evidenceSearch: (query, {required limit, anyLabelOf, diagnostics}) async =>
              throw StateError('evidence unavailable'),
        ),
        _owner,
      );
      expect(result.evidence, isEmpty);
      expect(result.evidenceDegraded, isTrue);
      expect(result.wiki.results.map((item) => item.locator), contains('wiki/eng.md'));
      expect(result.wiki.degraded, isFalse);
      expect(result.facts.map((item) => item.value), contains('eng'));
      expect(result.graphDegraded, isFalse);
    });

    test('hybrid evidence fallback reports degradation and keeps the lexical hit', () async {
      final result = await read(
        KnowledgeReadAuthority(
          kg: graph,
          mcpClients: const [],
          evidenceSearch: (query, {required limit, anyLabelOf, diagnostics}) async {
            diagnostics?.call(
              SearchDiagnostics(
                candidates: const [],
                degradations: const [MemorySearchDegradation(layer: 'evidence', reason: 'embeddingFailure')],
              ),
            );
            return [
              SearchResult(
                id: 'evidence:git%3Adartclaw:123',
                chunk: 'release runs on Tuesdays',
                chunkIndex: 0,
                metadata: const {'url': 'https://example.com/c/1', 'author': 'kim'},
                timestamp: DateTime.utc(2026),
                score: 1,
              ),
            ];
          },
        ),
        _owner,
      );
      expect(result.evidence.single.text, 'release runs on Tuesdays');
      expect(result.evidenceDegraded, isTrue);
    });

    test('scoped wiki and graph reads filter before candidate ranking, preserving unscoped order', () async {
      const filteredFacts = ['public', 'eng-sales', 'eng', 'eng', 'eng-sales', 'public'];
      const unfilteredFacts = [
        'unlabelled',
        'public',
        'eng-sales',
        'sales',
        'eng',
        'eng',
        'sales',
        'eng-sales',
        'public',
        'unlabelled',
      ];
      for (final (caller, pages, facts) in [
        (eng, scopedPages, filteredFacts),
        (delegated, scopedPages, filteredFacts),
        (publicOnly, ['eng-public'], ['public', 'public']),
        (_owner, unfilteredPages, unfilteredFacts),
        (plain, unfilteredPages, unfilteredFacts),
        (_client('open'), unfilteredPages, unfilteredFacts),
      ]) {
        final result = await read(authority, caller);
        expect(result.wiki.results.map((item) => item.locator), [for (final name in pages) 'wiki/$name.md']);
        expect(result.facts.map((fact) => fact.value), facts);
        expect(result.graphDegraded, isFalse);
        expect(result.wiki.degraded, isFalse);
      }
      expect(File(logger.auditFilePath).existsSync(), isFalse);
    });

    test('unresolved research is audited once per call across several entities', () async {
      final denied = [
        (_client('ghost'), 'mcp-client:ghost'),
        (unknown, 'channel:slack:group:C0GONE'),
        (unknownDelegate, 'channel:slack:group:C0GONE'),
      ];
      for (final (caller, _) in denied) {
        final result = await read(authority, caller);
        expect(result.wiki.results, isEmpty);
        expect(result.facts, isEmpty);
        expect(result.graphDegraded, isFalse);
      }
      final entries = File(logger.auditFilePath)
          .readAsLinesSync()
          .map((line) => AuditEntry.fromJson(jsonDecode(line) as Map<String, dynamic>));
      expect(entries.map((entry) => (entry.reader, entry.principal, entry.tool, entry.decision)), [
        for (final (caller, reader) in denied) (reader, caller.authorityId, 'context_research', 'deny'),
      ]);
    });

    test('graph failure leaves the wiki available at the research boundary', () async {
      final backend = await openPreparedTaskBackend();
      addTearDown(backend.close);
      final result = await read(
        KnowledgeReadAuthority(
          kg: _UnavailableGraph(backend),
          mcpClients: const [],
          wiki: WikiSearchSource(workspaceDir: workspace.path),
        ),
        _owner,
      );
      expect(result.graphDegraded, isTrue);
      expect(result.facts, isEmpty);
      expect(result.wiki.degraded, isFalse);
      expect(result.wiki.results.map((item) => item.locator), contains('wiki/eng.md'));
    });
  });

  for (final tool in ['kg_query', 'kg_timeline', 'kg_contradictions']) {
    Future<List<KnowledgeFact>> read(McpCallerContext caller) async => switch (tool) {
      'kg_query' => authority.query(caller: caller, tool: tool, entity: 'release'),
      'kg_timeline' => authority.timeline(caller: caller, tool: tool, entity: 'release'),
      _ => (await authority.contradictions(
        caller: caller,
        tool: tool,
        entity: 'release',
        predicate: 'status',
        value: 'incoming',
      )).map((item) => item.existing).toList(),
    };

    test('$tool returns only the resolved reader\'s labels', () async {
      for (final (caller, expected) in [
        (_owner, ['eng', 'sales', 'eng-sales', 'public', 'unlabelled']),
        (_client('open'), ['eng', 'sales', 'eng-sales', 'public', 'unlabelled']),
        (_client('eng'), ['eng', 'eng-sales', 'public']),
        (_client('none'), ['public']),
      ]) {
        expect((await read(caller)).map((fact) => fact.value), unorderedEquals(expected), reason: caller.authorityId);
      }
      expect(File(logger.auditFilePath).existsSync(), isFalse);
    });

    test('$tool refuses and audits each unresolved reader once', () async {
      const misidentified = McpCallerContext(
        authorityId: 'unknown',
        sourceEvent: 'test',
        knowledgeScope: McpKnowledgeScope.sharedOnly,
      );
      final callers = [_client('ghost'), misidentified];
      for (final caller in callers) {
        expect(await read(caller), isEmpty);
      }
      final entries = File(logger.auditFilePath).readAsLinesSync().map((line) {
        return AuditEntry.fromJson(jsonDecode(line) as Map<String, dynamic>);
      }).toList();
      expect(entries, hasLength(2));
      for (final (index, entry) in entries.indexed) {
        expect(entry.guard, 'KnowledgeReadAuthority');
        expect(entry.hook, 'knowledge_read');
        expect(entry.decision, 'deny');
        expect(entry.tool, tool);
        expect(entry.reader, callers[index].authorityId);
        expect(entry.principal, callers[index].authorityId);
      }
    });
  }
}

final class _UnavailableGraph extends TemporalKnowledgeGraphService {
  new(super.backend);

  @override
  Future<KnowledgeFact?> factById(int id, {DomainLabels? anyLabelOf}) async => throw StateError('graph unavailable');

  @override
  Future<List<KnowledgeFact>> query({
    required String entity,
    String? predicate,
    String? asOf,
    bool includeInvalidated = false,
    DomainLabels? anyLabelOf,
  }) async => throw StateError('graph unavailable');
}

final class _EvidenceQueryBackend implements DatabaseBackend {
  final parameters = <List<Object?>>[];
  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> parameters = const []]) async {
    this.parameters.add(parameters);
    final id = parameters[1];
    final labels = const {'engineering': 'eng', 'public': 'public', 'sales': 'sales', 'unlabelled': ''}[id];
    if (labels == null || (parameters.length == 3 && !(parameters[2] as String).contains('"$labels"'))) {
      return const [];
    }
    return [
      {
        'title': null,
        'body': '$id text',
        'url': 'https://example.test/$id',
        'author': 'Kim',
        'created_at': '2026-11-01T00:00:00.000Z',
        'domains': labels,
      },
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
