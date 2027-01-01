import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/knowledge/knowledge_read_authority.dart';
import 'package:dartclaw_runtime/src/templates/sidebar.dart';
import 'package:dartclaw_runtime/src/web/pages/knowledge_hub_page.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show InMemoryTemporalKnowledgeGraphService, openPreparedTaskBackend;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../test_utils.dart';
import '../../helpers/knowledge_label_fixture.dart';
import '../../helpers/search_index_test_support.dart';

void main() {
  late Directory tempDir;
  late SessionService sessions;
  late DatabaseBackend taskBackend;
  late FullTextIndex memory;
  late TemporalKnowledgeGraphService kg;

  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(() => resetTemplates());

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('knowledge_hub_page_test_');
    sessions = SessionService(baseDir: tempDir.path);
    taskBackend = await openPreparedTaskBackend();
    memory = await prepareMemoryIndex();
    kg = InMemoryTemporalKnowledgeGraphService();
    _writeFile(tempDir, 'wiki/onboarding.md', 'Merge queue onboarding keeps source links.');
    _writeFile(tempDir, 'inbox/merge-note.md', 'Merge source landed in the inbox.');
    await memory.replaceAll([
      SearchDocument(
        id: '00000000-0000-4000-8000-000000000001',
        chunks: const ['Merge memory keeps durable context.'],
        metadata: const {'source': 'memory', 'role': 'memory', 'provenance': 'unknown'},
        timestamp: DateTime.utc(2026),
      ),
    ], userId: 'owner');
    await kg.addFact(
      entity: 'Merge queue',
      predicate: 'policy',
      value: 'requires green checks',
      validFrom: '2026-01-01T00:00:00Z',
      source: 'wiki/onboarding.md',
    );
  });

  tearDown(() async {
    await taskBackend.close();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('S01 and S03 render all layer badges, source links, and shared attribution', () async {
    final html = await _renderHtml(tempDir, sessions, memory, kg, path: '/knowledge?q=merge');

    expect(html, contains('READ-ONLY'));
    expect(html, contains('layer-badge--wiki'));
    expect(html, contains('layer-badge--kg'));
    expect(html, contains('layer-badge--memory'));
    expect(html, contains('layer-badge--inbox'));
    expect(html, contains('href="/knowledge/wiki/wiki/onboarding.md"'));
    expect(html, contains('source-attribution'));
    expect(html, contains('citation-marker'));
  });

  test('Hub shows sorted labels on their own rows and marks only unlabelled records', () async {
    await seedKnowledgeLabels(tempDir, kg);
    _writeFile(tempDir, 'inbox/release-note.md', 'The release arrived.');
    await memory.replaceAll([
      SearchDocument(
        id: '00000000-0000-4000-8000-000000000002',
        chunks: const ['The release memory.'],
        metadata: const {'source': 'memory', 'role': 'memory', 'provenance': 'unknown'},
        timestamp: DateTime.utc(2026),
      ),
    ], userId: 'owner');

    for (final path in ['/knowledge?q=release', '/knowledge?layer=wiki']) {
      final html = await _renderHtml(tempDir, sessions, memory, kg, path: path);
      final cards = _resultCards(html);
      for (final (slug, labels) in [
        ('release', ['eng', 'ops']),
        ('pricing', ['public']),
        ('draft', <String>[]),
        ('notes', <String>[]),
      ]) {
        _expectLabels(cards.singleWhere((card) => card.contains('href="/knowledge/wiki/wiki/$slug.md"')), labels);
      }
      if (path.contains('q=')) {
        for (final (value, labels) in [
          ('engineering', ['eng']),
          ('sales', ['public', 'sales']),
          ('unlabelled', <String>[]),
        ]) {
          _expectLabels(cards.singleWhere((card) => card.contains('audience: $value')), labels);
        }
        for (final layer in ['memory', 'inbox']) {
          final card = cards.singleWhere((card) => card.contains('layer-badge--$layer'));
          expect(card, isNot(contains('class="chip-name"')));
          expect(card, isNot(contains('>Unlabelled<')));
        }
      }
    }
  });

  test('Hub shows live evidence and external attribution only for a search', () async {
    final fixture = await seedKnowledgeEvidence();
    final wiki = WikiSearchSource(workspaceDir: tempDir.path);
    final evidence = EvidenceStore(fixture.store);
    final page = KnowledgeHubPage(
      hubGetter: () => knowledgeHubServiceForWorkspace(
        workspaceDir: tempDir.path,
        memoryIndex: memory,
        kg: kg,
        searchBackend: ComposedSearchBackend(
          personal: LexicalSearchBackend(index: memory),
          wiki: wiki,
          evidence: (query, {required limit, anyLabelOf, diagnostics}) async => fixture.hits,
        ),
        knowledgeReads: KnowledgeReadAuthority(kg: kg, mcpClients: const [], wiki: wiki, evidence: evidence),
      ),
    );
    for (final path in ['/knowledge?q=release', '/knowledge?q=release&layer=evidence']) {
      final html = await _renderHtml(tempDir, sessions, memory, kg, path: path, page: page);
      final cards = _resultCards(html).where((card) => card.contains('layer-badge--evidence')).toList();
      expect(cards, hasLength(2));
      for (final (card, id, author, label) in [(cards[0], 1, 'kim', 'eng'), (cards[1], 2, 'lee', 'Unlabelled')]) {
        expect(card, contains('>EVIDENCE<'));
        final row = card.split('class="source-attribution').first;
        expect(row, contains('>third-party<'));
        expect(row, contains('>$author<'));
        expect(row, contains('>$label<'));
        final linkAttrs = 'href="https://example.com/c/$id" rel="noopener noreferrer"';
        expect(row, matches(RegExp('<h2 class="knowledge-result-title">\\s*<a $linkAttrs>')));
        expect(row, contains('<a class="source-link" $linkAttrs>'));
        expect(card, isNot(contains('href="/knowledge/')));
      }
      expect(html, isNot(contains('retired record')));
    }
    for (final path in ['/knowledge', '/knowledge?layer=evidence', '/knowledge?q=release&layer=wiki']) {
      final html = await _renderHtml(tempDir, sessions, memory, kg, path: path, page: page);
      expect(_resultCards(html).where((card) => card.contains('layer-badge--evidence')), isEmpty);
      if (path == '/knowledge?layer=evidence') {
        expect(html, contains('Search to find evidence'));
        expect(html, contains('name="q"'));
      }
    }
  });

  test('S01 renders canonical memory roles as distinct operator labels', () async {
    final page = KnowledgeHubPage(
      hubGetter: () => knowledgeHubServiceForWorkspace(
        workspaceDir: tempDir.path,
        memoryIndex: memory,
        kg: kg,
        searchBackend: const _RoleSearchBackend(),
      ),
    );

    final html = await _renderHtml(tempDir, sessions, memory, kg, path: '/knowledge?q=role', page: page);

    for (final label in ['CURATED', 'ARCHIVE', 'OBSERVATION', 'LEARNING']) {
      expect(html, contains('>$label<'), reason: label);
    }
  });

  test('S02 scopes the KG chip to KG results only', () async {
    final html = await _renderHtml(tempDir, sessions, memory, kg, path: '/knowledge?q=merge&layer=kg');

    expect(html, contains('layer-badge--kg'));
    expect(html, isNot(contains('layer-badge--wiki')));
    expect(html, isNot(contains('layer-badge--memory')));
    expect(html, isNot(contains('layer-badge--inbox')));
  });

  test('OC01 lists wiki content without a search query', () async {
    final html = await _renderHtml(tempDir, sessions, memory, kg, path: '/knowledge?layer=wiki');

    expect(html, contains('layer-badge--wiki'));
    expect(html, contains('href="/knowledge/wiki/wiki/onboarding.md"'));
    expect(html, isNot(contains('No wiki pages yet.')));
  });

  test('pagination names the page alone and offers Next only when a further page exists', () async {
    // 30 wiki pages with the seeded one, 12 per page: three pages.
    for (var i = 0; i < 29; i++) {
      _writeFile(tempDir, 'wiki/page-$i.md', 'Wiki page $i.');
    }

    for (final (page, previous, next) in [(1, false, true), (2, true, true), (3, true, false)]) {
      final html = await _renderHtml(tempDir, sessions, memory, kg, path: '/knowledge?layer=wiki&page=$page');
      final pager = RegExp(r'<nav class="pager"[\s\S]*?</nav>').stringMatch(html)!;
      expect(pager, contains('>Page $page<'), reason: 'page $page');
      expect(pager.contains('>Previous<'), previous, reason: 'Previous on page $page');
      expect(pager.contains('>Next<'), next, reason: 'Next on page $page');
    }

    final single = await _renderHtml(tempDir, sessions, memory, kg, path: '/knowledge?layer=memory');
    expect(single, isNot(contains('class="pager"')));
  });

  test('every wiki page is reachable by paging, and a layer count that was cut short says so', () async {
    for (var i = 0; i < 99; i++) {
      _writeFile(tempDir, 'wiki/page-$i.md', 'Wiki page $i.');
    }

    final seen = <String>{};
    var pages = 0;
    for (var html = ''; pages == 0 || html.contains('>Next<');) {
      pages++;
      html = await _renderHtml(tempDir, sessions, memory, kg, path: '/knowledge?layer=wiki&page=$pages');
      seen.addAll(RegExp('href="/knowledge/wiki/(wiki/[^"]+)"').allMatches(html).map((match) => match[1]!));
      expect(html, contains(pages >= 8 ? '>100<' : '>${pages * 12 + 12}+<'), reason: 'wiki count on page $pages');
    }
    expect(pages, 9);
    expect(seen, hasLength(100));
  });

  test('S04 renders no write controls while keeping read-only search and attribution controls', () async {
    final html = await _renderHtml(tempDir, sessions, memory, kg, path: '/knowledge?q=merge');
    final hubHtml = html.substring(html.indexOf('knowledge-hub-page'));

    expect(hubHtml, contains('method="get"'));
    expect(hubHtml, isNot(contains('method="post"')));
    expect(hubHtml.toLowerCase(), isNot(contains('delete')));
    expect(hubHtml.toLowerCase(), isNot(contains('save')));
    expect(hubHtml.toLowerCase(), isNot(contains('edit')));
    expect(hubHtml.toLowerCase(), isNot(contains('create')));
  });

  test('S05 renders inbox-specific empty state with search and summary still visible', () async {
    Directory('${tempDir.path}/inbox').deleteSync(recursive: true);

    final html = await _renderHtml(tempDir, sessions, memory, kg, path: '/knowledge?layer=inbox');

    expect(html, contains('class="empty-state-title t-label">Inbox is clear<'));
    expect(html, contains('Captured items awaiting triage appear here.'));
    expect(html, contains('class="list-toolbar"'));
    expect(html, contains('class="form-input form-input--search"'));
    expect(html, contains('knowledge-summary-strip'));
  });

  test('S06 renders partial failure notice without returning 500', () async {
    final response = await _render(
      page: KnowledgeHubPage(
        hubGetter: () => knowledgeHubServiceForWorkspace(
          workspaceDir: tempDir.path,
          memoryIndex: memory,
          kg: _ThrowingKg(taskBackend),
        ),
      ),
      path: '/knowledge?q=merge',
      sessions: sessions,
    );
    final html = await response.readAsString();

    expect(response.statusCode, 200);
    expect(html, contains('Partial results'));
    expect(html, contains('KG'));
    expect(html, contains('layer-badge--wiki'));
    expect(html, contains('layer-badge--memory'));
    expect(html, contains('layer-badge--inbox'));
  });

  test('S07 no-match search renders broaden query empty state', () async {
    final html = await _renderHtml(tempDir, sessions, memory, kg, path: '/knowledge?q=zzznomatch');

    expect(html, contains('class="empty-state-title t-label">No results<'));
    expect(html, contains('Broaden it or switch layers.'));
    expect(html, isNot(contains('Merge memory keeps durable context.')));
  });

  test('the Hub resolves a labelled wiki citation as owner when a filtered client is configured', () async {
    _writeFile(tempDir, 'wiki/sales.md', '---\ndomains: [sales]\n---\n# Sales Review\nSales rollup evidence.');
    final reads = KnowledgeReadAuthority(
      kg: kg,
      wiki: WikiSearchSource(workspaceDir: tempDir.path),
      mcpClients: [
        McpClientConfig(
          name: 'eng',
          tokenReference: 'ENG',
          token: 'eng',
          domains: DomainLabels.parse(['eng'], field: 'domains'),
        ),
      ],
    );
    KnowledgeHubPage page({SearchBackend? searchBackend}) => KnowledgeHubPage(
      hubGetter: () => knowledgeHubServiceForWorkspace(
        workspaceDir: tempDir.path,
        memoryIndex: memory,
        kg: kg,
        knowledgeReads: reads,
        searchBackend: searchBackend,
      ),
    );
    final html = await _renderHtml(tempDir, sessions, memory, kg, path: '/knowledge?q=rollup', page: page());
    expect(html, contains('Sales Review'));
    expect(html, contains('/knowledge/wiki/wiki/sales.md'));
    expect(html, isNot(contains('Unverified')));

    final staleHtml = await _renderHtml(
      tempDir,
      sessions,
      memory,
      kg,
      path: '/knowledge?q=rollup&layer=wiki',
      page: page(searchBackend: const _UnresolvedSearchBackend()),
    );
    expect(staleHtml, contains('private wiki snippet'));
    expect(staleHtml, contains('Unverified'));
    expect(staleHtml, isNot(contains('wiki/private-source.md')));
  });

  test('unresolved sources are checked once and expose no authoritative title or link', () async {
    final resolver = _RecordingResolver();
    final page = KnowledgeHubPage(
      resolver: resolver,
      hubGetter: () => knowledgeHubServiceForWorkspace(
        workspaceDir: tempDir.path,
        memoryIndex: memory,
        kg: kg,
        searchBackend: const _UnresolvedSearchBackend(),
      ),
    );

    final html = await _renderHtml(tempDir, sessions, memory, kg, path: '/knowledge?q=unverified', page: page);

    expect(resolver.refs.map((ref) => ref.locator), {'00000000-0000-4000-8000-000000000001', 'wiki/private-source.md'});
    expect(resolver.refs, hasLength(2));
    expect(html, contains('private memory snippet'));
    expect(html, contains('private wiki snippet'));
    expect(html, contains('Unverified'));
    expect(html, isNot(contains('Private memory title')));
    expect(html, isNot(contains('Private Source')));
    expect(html, isNot(contains('00000000-0000-4000-8000-000000000001')));
    expect(html, isNot(contains('wiki/private-source.md')));
  });
}

Future<String> _renderHtml(
  Directory tempDir,
  SessionService sessions,
  FullTextIndex memory,
  TemporalKnowledgeGraphService kg, {
  String path = '/knowledge',
  KnowledgeHubPage? page,
}) async {
  final response = await _render(
    path: path,
    page:
        page ??
        KnowledgeHubPage(
          hubGetter: () => knowledgeHubServiceForWorkspace(workspaceDir: tempDir.path, memoryIndex: memory, kg: kg),
        ),
    sessions: sessions,
  );
  expect(response.statusCode, 200);
  return response.readAsString();
}

Future<Response> _render({required String path, required KnowledgeHubPage page, required SessionService sessions}) {
  return page.handler(
    Request('GET', Uri.parse('http://localhost$path')),
    PageContext(
      sessions: sessions,
      sidebarData: () async => _emptySidebarData,
      restartBannerHtml: () => '',
      buildNavItems: ({required String activePage}) => const [],
    ),
  );
}

Iterable<String> _resultCards(String html) =>
    RegExp(r'<article class="card knowledge-result-body">[\s\S]*?</article>').allMatches(html).map((m) => m[0]!);

void _expectLabels(String html, List<String> labels) {
  expect(RegExp(r'class="chip-name">([^<]+)<').allMatches(html).map((m) => m[1]), labels);
  expect(html.contains('>Unlabelled<'), labels.isEmpty);
}

void _writeFile(Directory tempDir, String relativePath, String body) {
  final file = File('${tempDir.path}/$relativePath');
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(body);
}

final _emptySidebarData = (
  main: null,
  dmChannels: <SidebarSession>[],
  groupChannels: <SidebarSession>[],
  activeEntries: <SidebarSession>[],
  archivedEntries: <SidebarSession>[],
  waitingCount: 0,
  showChannels: true,
  tasksEnabled: false,
  activeSessionId: null,
);

final class _ThrowingKg extends TemporalKnowledgeGraphService {
  new(super.backend);

  @override
  Future<List<KnowledgeFact>> allFacts({String? asOf, String? search, int? limit}) async => throw StateError('boom');
}

final class _RoleSearchBackend implements SearchBackend {
  const new();

  @override
  Future<void> indexAfterWrite() async {}

  @override
  Future<MemorySearchResult?> resolve(String locator, {String userId = 'owner'}) async => null;

  @override
  Future<MemorySearchOutcome> search(
    String query, {
    int limit = 10,
    String userId = 'owner',
    Set<SearchResultLayer>? layers,
    DomainLabels? anyLabelOf,
  }) async {
    const roles = ['topic', 'archive', 'observation', 'learning'];
    return MemorySearchOutcome(
      results: [
        for (var index = 0; index < roles.length; index++)
          MemorySearchResult.canonical(
            text: '${roles[index]} role result',
            source: roles[index],
            score: index.toDouble(),
            role: roles[index],
            provenance: 'test',
            locator: '00000000-0000-0000-0000-00000000000${index + 1}',
            entryId: '00000000-0000-0000-0000-00000000000${index + 1}',
            entryRevision: 1,
          ),
      ],
    );
  }
}

final class _UnresolvedSearchBackend implements SearchBackend {
  const new();

  @override
  Future<void> indexAfterWrite() async {}

  @override
  Future<MemorySearchResult?> resolve(String locator, {String userId = 'owner'}) async => null;

  @override
  Future<MemorySearchOutcome> search(
    String query, {
    int limit = 10,
    String userId = 'owner',
    Set<SearchResultLayer>? layers,
    DomainLabels? anyLabelOf,
  }) async {
    return MemorySearchOutcome(
      results: [
        MemorySearchResult.canonical(
          text: 'private memory snippet',
          source: 'topic',
          category: 'Private memory title',
          score: 1,
          role: 'topic',
          provenance: 'test',
          locator: '00000000-0000-4000-8000-000000000001',
          entryId: '00000000-0000-4000-8000-000000000001',
          entryRevision: 1,
        ),
        const MemorySearchResult(
          text: 'private wiki snippet',
          source: 'wiki/private-source.md',
          score: 0,
          role: 'wiki',
          provenance: 'test',
          locator: 'wiki/private-source.md',
        ),
      ],
    );
  }
}

final class _RecordingResolver implements CitationSourceResolver {
  final refs = <SourceRef>[];

  @override
  Future<SourceRef?> resolve(SourceRef ref) async {
    refs.add(ref);
    return null;
  }
}
