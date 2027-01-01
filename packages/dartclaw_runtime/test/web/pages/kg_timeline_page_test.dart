import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/web/page_registry.dart';
import 'package:dartclaw_runtime/src/templates/sidebar.dart';
import 'package:dartclaw_runtime/src/web/pages/kg_timeline_page.dart';
import 'package:dartclaw_runtime/src/web/system_pages.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show InMemoryTemporalKnowledgeGraphService, openPreparedTaskBackend;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../helpers/knowledge_label_fixture.dart';
import '../../test_utils.dart';

void main() {
  late Directory tempDir;
  late SessionService sessions;
  late DatabaseBackend backend;
  late TemporalKnowledgeGraphService kg;

  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(() => resetTemplates());

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('kg_timeline_page_test_');
    sessions = SessionService(baseDir: tempDir.path);
    backend = await openPreparedTaskBackend();
    kg = InMemoryTemporalKnowledgeGraphService();
  });

  tearDown(() async {
    await backend.close();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('renders category groups ordered by validity windows', () async {
    await kg.addFact(
      entity: 'Project Status',
      predicate: 'phase',
      value: 'beta',
      validFrom: '2026-02-01T00:00:00Z',
      source: 'wiki/status.md',
    );
    await kg.addFact(
      entity: 'Architecture Decisions',
      predicate: 'database',
      value: 'postgresql',
      validFrom: '2026-01-01T00:00:00Z',
      source: 'wiki/architecture.md',
    );
    await kg.addFact(
      entity: 'Architecture Decisions',
      predicate: 'database',
      value: 'postgresql-wal',
      validFrom: '2026-03-01T00:00:00Z',
      source: 'wiki/architecture.md',
    );

    final html = await _renderHtml(KgTimelinePage(kgGetter: () => kg), sessions);

    expect(html.indexOf('architecture decisions'), lessThan(html.indexOf('project status')));
    expect(html.indexOf('2026-01-01T00:00:00.000Z'), lessThan(html.indexOf('2026-03-01T00:00:00.000Z')));
    expect(html, contains('valid_from'));
    expect(html, contains('valid_to'));
    expect(html, contains('ongoing'));
  });

  test('each timeline fact displays its own normalized labels or the unlabelled mark', () async {
    await seedKnowledgeLabels(tempDir, kg);
    final html = await _renderHtml(KgTimelinePage(kgGetter: () => kg), sessions);
    final cards = RegExp(r'<article[^>]+id="fact-[0-9]+"[^>]*>[\s\S]*?</article>')
        .allMatches(html)
        .map((m) => m[0]!)
        .toList();
    expect(cards, hasLength(3));
    for (final (value, labels) in [
      ('engineering', ['eng']),
      ('sales', ['public', 'sales']),
      ('unlabelled', <String>[]),
    ]) {
      final card = cards.singleWhere((card) => card.contains('audience: $value'));
      expect(RegExp(r'class="chip-name">([^<]+)<').allMatches(card).map((m) => m[1]), labels);
      expect(card.contains('>Unlabelled<'), labels.isEmpty);
    }
  });

  test('keeps superseded and contradicting facts visible', () async {
    final oldId = await kg.addFact(
      entity: 'Project Status',
      predicate: 'phase',
      value: 'alpha',
      validFrom: '2026-01-01T00:00:00Z',
      source: 'wiki/status.md',
    );
    await kg.invalidate(id: oldId, invalidatedAt: '2026-02-01T00:00:00Z', reason: 'phase changed');
    await kg.addFact(
      entity: 'Project Status',
      predicate: 'phase',
      value: 'beta',
      validFrom: '2026-02-01T00:00:00Z',
      source: 'wiki/status.md',
    );
    await kg.addFact(
      entity: 'Architecture Decisions',
      predicate: 'database',
      value: 'postgresql',
      validFrom: '2026-01-01T00:00:00Z',
      source: 'wiki/architecture.md',
    );
    await kg.addFact(
      entity: 'Architecture Decisions',
      predicate: 'database',
      value: 'postgres',
      validFrom: '2026-01-02T00:00:00Z',
      source: 'inbox/architecture.md',
    );

    final html = await _renderHtml(KgTimelinePage(kgGetter: () => kg), sessions);

    expect(html, contains('alpha'));
    expect(html, contains('superseded'));
    expect(html, contains('postgresql'));
    expect(html, contains('postgres'));
    expect(html, contains('conflict cluster'));
    expect(RegExp(r'class="card kg-fact-card').allMatches(html), hasLength(4));
  });

  test('renders active-as-of and future-dated facts while now clears the query', () async {
    await kg.addFact(
      entity: 'Project Status',
      predicate: 'phase',
      value: 'alpha',
      validFrom: '2025-08-01T00:00:00Z',
      validTo: '2026-01-15T00:00:00Z',
      source: 'wiki/status.md',
    );
    await kg.addFact(
      entity: 'Project Status',
      predicate: 'phase',
      value: 'beta',
      validFrom: '2026-01-15T00:00:00Z',
      source: 'wiki/status.md',
    );

    final html = await _renderHtml(
      KgTimelinePage(kgGetter: () => kg),
      sessions,
      path: '/knowledge/timeline?as_of=2025-09-01T00:00:00Z',
    );

    expect(html, contains('active-as-of'));
    expect(html, contains('not-yet-valid'));
    expect(
      html,
      contains('href="/knowledge/timeline"><span class="icon icon-x" aria-hidden="true"></span> Reset filters</a>'),
    );
  });

  test('date-only as-of uses the KG UTC parser for active classification', () async {
    await kg.addFact(
      entity: 'Project Status',
      predicate: 'phase',
      value: 'alpha',
      validFrom: '2025-09-01T00:00:00Z',
      source: 'wiki/status.md',
    );

    final html = await _renderHtml(
      KgTimelinePage(kgGetter: () => kg),
      sessions,
      path: '/knowledge/timeline?as_of=2025-09-01',
    );

    expect(html, contains('active-as-of'));
    expect(html, isNot(contains('not-yet-valid')));
  });

  test('future contradictory facts are not rendered as active conflicts in as-of view', () async {
    await kg.addFact(
      entity: 'Architecture Decisions',
      predicate: 'database',
      value: 'postgresql',
      validFrom: '2026-01-15T00:00:00Z',
      source: 'wiki/architecture.md',
    );
    await kg.addFact(
      entity: 'Architecture Decisions',
      predicate: 'database',
      value: 'postgres',
      validFrom: '2026-01-20T00:00:00Z',
      source: 'inbox/architecture.md',
    );

    final html = await _renderHtml(
      KgTimelinePage(kgGetter: () => kg),
      sessions,
      path: '/knowledge/timeline?as_of=2026-01-01T00:00:00Z',
    );

    expect(html, contains('not-yet-valid'));
    expect(html, isNot(contains('conflict cluster')));
  });

  test('historical resolved contradictions are rendered as conflicts in as-of view', () async {
    await kg.addFact(
      entity: 'Architecture Decisions',
      predicate: 'database',
      value: 'postgresql',
      validFrom: '2026-01-15T00:00:00Z',
      source: 'wiki/architecture.md',
    );
    final postgresId = await kg.addFact(
      entity: 'Architecture Decisions',
      predicate: 'database',
      value: 'postgres',
      validFrom: '2026-01-20T00:00:00Z',
      source: 'inbox/architecture.md',
    );
    await kg.invalidate(id: postgresId, invalidatedAt: '2026-02-01T00:00:00Z', reason: 'decision reverted');

    final html = await _renderHtml(
      KgTimelinePage(kgGetter: () => kg),
      sessions,
      path: '/knowledge/timeline?as_of=2026-01-25T00:00:00Z',
    );

    expect(html, contains('postgresql'));
    expect(html, contains('postgres'));
    expect(RegExp('conflict cluster').allMatches(html), hasLength(2));
  });

  test('rejects invalid as-of timestamps without rendering fact cards', () async {
    await kg.addFact(
      entity: 'Project Status',
      predicate: 'phase',
      value: 'alpha',
      validFrom: '2026-01-01T00:00:00Z',
      source: 'wiki/status.md',
    );

    final response = await _render(KgTimelinePage(kgGetter: () => kg), sessions, path: '/knowledge/timeline?as_of=bad');
    final html = await response.readAsString();

    expect(response.statusCode, 400);
    expect(html, contains('invalid as-of timestamp'));
    expect(html, isNot(contains('kg-fact-card')));
  });

  test('unknown category renders the empty state', () async {
    await kg.addFact(
      entity: 'Project Status',
      predicate: 'phase',
      value: 'alpha',
      validFrom: '2026-01-01T00:00:00Z',
      source: 'wiki/status.md',
    );

    final html = await _renderHtml(
      KgTimelinePage(kgGetter: () => kg),
      sessions,
      path: '/knowledge/timeline?category=Architecture%20Decisions',
    );

    expect(html, contains('class="empty-state-title t-label">No facts in this category<'));
    expect(html, contains('Reset the filters or try another category.'));
    expect(html, isNot(contains('alpha')));
  });

  test('KG read failure renders an error and no fact cards', () async {
    final throwing = _ThrowingKg(backend);

    final response = await _render(KgTimelinePage(kgGetter: () => throwing), sessions);
    final html = await response.readAsString();

    expect(response.statusCode, 500);
    expect(html, contains('Temporal KG query failed.'));
    expect(html, isNot(contains('kg-fact-card')));
  });

  test('renders shared attribution and unverified fallback', () async {
    await kg.addFact(
      entity: 'Project Status',
      predicate: 'phase',
      value: 'alpha',
      validFrom: '2026-01-01T00:00:00Z',
      source: 'wiki/status.md',
    );

    final attributed = await _renderHtml(KgTimelinePage(kgGetter: () => kg), sessions);
    final unattributed = await _renderHtml(
      KgTimelinePage(kgGetter: () => kg, resolver: const _NeverResolver()),
      sessions,
    );

    expect(attributed, contains('source-attribution'));
    expect(attributed, contains('layer-badge--kg'));
    expect(attributed, contains('/knowledge/timeline#fact-1'));
    expect(unattributed, contains('Unverified'));
  });

  test('renders read-only controls only', () async {
    await kg.addFact(
      entity: 'Project Status',
      predicate: 'phase',
      value: 'alpha',
      validFrom: '2026-01-01T00:00:00Z',
      source: 'wiki/status.md',
    );

    final html = await _renderHtml(KgTimelinePage(kgGetter: () => kg), sessions);

    expect(html, isNot(contains('name="value"')));
    expect(html, isNot(contains('kg_add')));
    expect(html, isNot(contains('kg_invalidate')));
    expect(html, isNot(contains('method="post"')));
    expect(html, isNot(contains('Delete')));
  });

  test('keeps Knowledge active in top-level navigation', () async {
    final registry = PageRegistry();
    registerSystemDashboardPages(registry, showHealth: false, showMemory: false, showScheduling: false);

    final response = await _render(KgTimelinePage(kgGetter: () => kg), sessions, buildNavItems: registry.navItems);
    final html = await response.readAsString();
    final navStart = html.indexOf('<nav class="sidebar-system-panel"');
    final navEnd = html.indexOf('</nav>', navStart);
    final sidebarNav = html.substring(navStart, navEnd);

    expect(response.statusCode, 200);
    expect(
      sidebarNav,
      matches(RegExp(r'class="sidebar-nav-item active"[^>]*href="/knowledge"[^>]*aria-current="page"')),
    );
    expect(sidebarNav, isNot(contains('href="/knowledge/timeline"')));
  });
}

Future<Response> _render(
  KgTimelinePage page,
  SessionService sessions, {
  String path = '/knowledge/timeline',
  List<NavItem> Function({required String activePage})? buildNavItems,
}) {
  return page.handler(
    Request('GET', Uri.parse('http://localhost$path')),
    PageContext(
      sessions: sessions,
      sidebarData: () async => _emptySidebarData,
      restartBannerHtml: () => '',
      buildNavItems: buildNavItems ?? ({required String activePage}) => const [],
    ),
  );
}

Future<String> _renderHtml(KgTimelinePage page, SessionService sessions, {String path = '/knowledge/timeline'}) async {
  final response = await _render(page, sessions, path: path);
  expect(response.statusCode, 200);
  return response.readAsString();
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

final class _NeverResolver implements CitationSourceResolver {
  const new();

  @override
  Future<SourceRef?> resolve(SourceRef ref) async => null;
}

final class _ThrowingKg extends TemporalKnowledgeGraphService {
  new(super.backend);

  @override
  Future<List<KnowledgeFact>> allFacts({String? asOf, String? search, int? limit}) async => throw StateError('boom');
}
