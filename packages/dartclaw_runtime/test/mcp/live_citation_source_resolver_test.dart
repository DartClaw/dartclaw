import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show InMemoryTemporalKnowledgeGraphService;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../helpers/evidence_read_fixture.dart';
import '../helpers/search_index_test_support.dart';

const _captureContext = MemoryCaptureContext(sourceLocator: 'test:citation-resolver');

void main() {
  test('reopens evidence under the caller and supplies only the live record attribution', () async {
    final fixture = EvidenceReadFixture()
      ..add('eng', 'Tuesdays', ['eng'])
      ..add('sales', 'Budget', ['sales'])
      ..add('public', 'Release', ['public'])
      ..add('open', 'Repository', []);
    final authority = KnowledgeReadAuthority(
      kg: InMemoryTemporalKnowledgeGraphService(),
      mcpClients: const [],
      evidence: EvidenceStore(fixture),
      allowlistRows: GroupConfigResolver.fromChannelEntries({
        ChannelType.slack: [
          GroupEntry(
            id: 'C0ENG',
            domains: DomainLabels.parse(['eng'], field: 'domains'),
          ),
        ],
      }),
    );
    final caller = McpCallerContext(
      authorityId: 'agent:eng-helper',
      sourceEvent: 'test',
      turn: TurnProvenance.channel(
        channelType: ChannelType.slack,
        sessionKey: 'agent:eng-helper:slack:group:C0ENG',
        admittingRow: const AllowlistRowRef(ChannelType.slack, AllowlistKind.group, 'C0ENG'),
      ),
    );
    final research = LiveCitationSourceResolver(authority: authority, caller: caller, path: 'context_research');
    final hub = LiveCitationSourceResolver(
      authority: authority,
      caller: const McpCallerContext(authorityId: 'owner', sourceEvent: 'test', deployment: true),
      path: 'knowledge_hub',
    );
    for (final (id, labels, admitted) in [
      ('eng', ['eng'], true),
      ('sales', ['sales'], false),
      ('public', ['public'], true),
      ('open', <String>[], false),
    ]) {
      final ref = SourceRef(
        layer: CitationLayer.evidence,
        locator: evidenceFixtureLocator(id),
        role: 'evidence',
        label: 'ignored',
        url: 'https://attacker.example/forged',
        author: 'invalid',
        sourceTime: DateTime.utc(1999),
        provenance: 'invalid',
      );
      final expected = {
        'layer': 'evidence',
        'locator': evidenceFixtureLocator(id),
        'role': 'evidence',
        'label': evidenceFixtureSource,
        'url': evidenceFixtureUrl(id),
        'author': 'kim',
        'sourceTime': '2026-11-01T00:00:00.000Z',
        'provenance': 'third-party',
      };
      final live = await hub.resolve(ref);
      expect(live?.toJson(), expected);
      expect(live?.labels?.values, labels);
      expect((await research.resolve(ref))?.toJson(), admitted ? expected : isNull);
    }
    for (final resolver in [hub, research]) {
      expect(
        await resolver.resolve(_ref(CitationLayer.evidence, evidenceFixtureLocator('unknown'), 'evidence')),
        isNull,
      );
      expect(await resolver.resolve(_ref(CitationLayer.evidence, evidenceFixtureLocator('eng'), 'wiki')), isNull);
    }
  });

  test('reopens role-discriminated canonical and native locators independently of search results', () async {
    final workspace = Directory.systemTemp.createTempSync('citation_resolver_');
    final corpus = MemoryCorpusService(workspaceDir: workspace.path);
    addTearDown(() async {
      await corpus.close();
      workspace.deleteSync(recursive: true);
    });
    final memory = await prepareMemoryIndex();
    final wiki = WikiSearchSource(workspaceDir: workspace.path);
    final search = ComposedSearchBackend(
      personal: LexicalSearchBackend(index: memory),
      wiki: wiki,
    );
    final handlers = createMemoryHandlers(
      memoryIndex: memory,
      memoryFile: MemoryFileService(corpusService: corpus),
      corpusService: corpus,
      searchBackend: search,
    );

    final first = await _add(handlers, corpus, topic: 'projects', content: 'same source text');
    final second = await _add(handlers, corpus, topic: 'preferences', content: 'same source text');
    final learning = _decode(
      await handlers.observe({'text': 'canonical learning', 'role': 'learning'}, _captureContext),
    );
    final learningId = learning['locator'] as String;
    final wikiFile = File(p.join(workspace.path, 'wiki', 'falcon.md'));
    wikiFile.parent.createSync(recursive: true);
    wikiFile.writeAsStringSync('Falcon wiki');
    final inboxFile = File(p.join(workspace.path, 'inbox', 'note.md'));
    inboxFile.parent.createSync(recursive: true);
    inboxFile.writeAsStringSync('Inbox note');
    final kg = InMemoryTemporalKnowledgeGraphService();
    final factId = await kg.addFact(
      entity: 'Falcon',
      predicate: 'status',
      value: 'green',
      validFrom: '2026-08-12T00:00:00Z',
      source: 'wiki/falcon.md',
    );
    final resolver = LiveCitationSourceResolver(
      corpus: corpus,
      authority: KnowledgeReadAuthority(kg: kg, mcpClients: const [], wiki: wiki),
      caller: const McpCallerContext(authorityId: 'owner', sourceEvent: 'test', deployment: true),
      path: 'knowledge_hub',
    );

    expect(first, isNot(second));
    expect(await resolver.resolve(_ref(CitationLayer.memory, first, 'topic')), isNotNull);
    expect(await resolver.resolve(_ref(CitationLayer.memory, second, 'topic')), isNotNull);
    expect(await resolver.resolve(_ref(CitationLayer.memory, first, 'archive')), isNull);
    expect(await resolver.resolve(_ref(CitationLayer.memory, 'MEMORY.md', 'topic')), isNull);
    expect(await resolver.resolve(_ref(CitationLayer.memory, learningId, 'learning')), isNotNull);
    expect(await resolver.resolve(_ref(CitationLayer.wiki, 'wiki/falcon.md', 'wiki')), isNotNull);
    expect(await resolver.resolve(_ref(CitationLayer.wiki, 'wiki/falcon.md', 'topic')), isNull);
    expect(await resolver.resolve(_ref(CitationLayer.wiki, 'wiki/falcon.md', null)), isNull);
    expect(await resolver.resolve(_ref(CitationLayer.kg, '$factId', 'kg')), isNotNull);
    expect(await resolver.resolve(_ref(CitationLayer.kg, '$factId', null)), isNull);
    expect(await resolver.resolve(_ref(CitationLayer.inbox, 'inbox/note.md', 'knowledge-inbox')), isNull);
    expect(await resolver.resolve(_ref(CitationLayer.inbox, 'inbox/note.md', null)), isNull);
  });
  test('channel citations reopen only visible wiki and graph records, while the Hub resolves all', () async {
    final workspace = Directory.systemTemp.createTempSync('citation_reader_');
    addTearDown(() => workspace.deleteSync(recursive: true));
    final wiki = Directory(p.join(workspace.path, 'wiki'))..createSync();
    final kg = InMemoryTemporalKnowledgeGraphService();
    final refs = <(SourceRef, bool)>[];
    final domains = DomainLabels.parse(['eng'], field: 'domains');
    for (final name in ['eng', 'sales', 'open']) {
      final page = File(p.join(wiki.path, '$name.md'));
      page.writeAsStringSync(name == 'open' ? 'release open' : '---\ndomains: [$name]\n---\nrelease $name');
      refs.add((_ref(CitationLayer.wiki, 'wiki/$name.md', 'wiki'), name == 'eng'));
      if (name == 'open') continue;
      final id = await kg.addFact(
        entity: 'release',
        predicate: 'status',
        value: name,
        validFrom: '2026-01-01',
        source: 'test',
        domains: DomainLabels.parse([name], field: 'domains'),
      );
      refs.add((_ref(CitationLayer.kg, '$id', 'kg'), name == 'eng'));
    }
    File(p.join(wiki.path, 'unreadable.md')).writeAsBytesSync([0xff]);
    final audit = GuardAuditLogger(dataDir: workspace.path);
    final reads = KnowledgeReadAuthority(
      kg: kg,
      mcpClients: const [],
      wiki: WikiSearchSource(workspaceDir: workspace.path),
      auditLogger: audit,
      allowlistRows: GroupConfigResolver.fromChannelEntries({
        ChannelType.slack: [GroupEntry(id: 'C0ENG', domains: domains)],
      }),
    );
    McpCallerContext row(String id) => McpCallerContext(
      authorityId: 'agent:helper',
      sourceEvent: 'test',
      turn: TurnProvenance.channel(
        channelType: ChannelType.slack,
        sessionKey: 'test',
        admittingRow: AllowlistRowRef(ChannelType.slack, AllowlistKind.group, id),
      ),
    );
    final filtered = LiveCitationSourceResolver(authority: reads, caller: row('C0ENG'), path: 'context_research');
    final hub = LiveCitationSourceResolver(
      authority: reads,
      caller: const McpCallerContext(authorityId: mcpStewardPrincipal, sourceEvent: 'test', deployment: true),
      path: 'knowledge_hub',
    );
    for (final (ref, visible) in refs) {
      expect(await filtered.resolve(ref), visible ? isNotNull : isNull, reason: ref.locator);
      expect(await hub.resolve(ref), isNotNull, reason: ref.locator);
    }
    expect(await filtered.resolve(_ref(CitationLayer.wiki, 'wiki/unreadable.md', 'wiki')), isNull);
    expect(File(audit.auditFilePath).existsSync(), isFalse);

    final gone = LiveCitationSourceResolver(authority: reads, caller: row('C0GONE'), path: 'context_research');
    expect(await gone.resolve(refs.first.$1), isNull);
    final entry = AuditEntry.fromJson(
      jsonDecode(File(audit.auditFilePath).readAsLinesSync().single) as Map<String, dynamic>,
    );
    expect(
      (entry.reader, entry.principal, entry.tool, entry.decision),
      ('channel:slack:group:C0GONE', 'agent:helper', 'context_research', 'deny'),
    );
  });
}

Future<String> _add(
  MemoryHandlers handlers,
  MemoryCorpusService corpus, {
  required String topic,
  required String content,
}) async {
  final revision = (await corpus.readCorpus()).index.metadata.revision;
  final response = _decode(
    await handlers.apply({
      'expectedRevision': revision,
      'operations': [
        {'kind': 'add', 'correlationId': topic, 'topic': topic, 'content': content},
      ],
    }, _captureContext),
  );
  return ((response['operations'] as Map<String, dynamic>)[topic] as Map<String, dynamic>)['entryId'] as String;
}

Map<String, dynamic> _decode(Map<String, dynamic> result) =>
    jsonDecode(((result['content'] as List).single as Map<String, dynamic>)['text'] as String) as Map<String, dynamic>;

SourceRef _ref(CitationLayer layer, String locator, String? role) =>
    SourceRef(layer: layer, locator: locator, label: locator, role: role);
