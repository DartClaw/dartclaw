import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show EventBus, KvService, MessageService, SessionService;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show Project, ProjectStatus;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show TaskService, initTemplates, resetTemplates;
import 'package:dartclaw_runtime/src/observability/run_metrics.dart';
import 'package:dartclaw_runtime/src/observability/run_metrics_query.dart';
import 'package:dartclaw_runtime/src/templates/sidebar.dart';
import 'package:dartclaw_runtime/src/web/dashboard_page.dart';
import 'package:dartclaw_runtime/src/web/page_registry.dart';
import 'package:dartclaw_runtime/src/web/pages/run_metrics_page.dart';
import 'package:dartclaw_runtime/src/web/system_pages.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeProjectService, InMemoryTaskRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowService;
import 'package:dartclaw_workflow/testing.dart' show InMemoryWorkflowRunRepository;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../runs/run_metrics_report_fixtures.dart';
import '../../test_utils.dart';

void main() {
  late _Fixture fixture;

  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(resetTemplates);
  setUp(() => fixture = _Fixture());
  tearDown(() => fixture.dispose());

  test('route, title and navGroup read /runs/metrics, Metrics and work, kept out of the navigation', () {
    final page = RunMetricsPage(query: fixture.query, showTasks: true);
    expect((page.route, page.title, page.navGroup), ('/runs/metrics', 'Metrics', 'work'));
    expect(page, isA<DashboardNavigationExclusion>());
  });

  test('S02 each card shows its total, per-run figure, definition and excluded runs, as visible text', () async {
    final html = (await fixture.render('/runs/metrics')).body;
    expect(_cards(html), [
      [
        'Human interventions',
        '6',
        '1.5 per run',
        runMetricDefinitions['Human interventions']!,
        '1 excluded: 1 scheduled',
      ],
      [
        'Start → accepted',
        '16m',
        '8m per run',
        runMetricDefinitions['Start → accepted']!,
        '3 excluded: 1 in review, 1 running, 1 scheduled',
      ],
      [
        'Tokens',
        '3.4M',
        '856.5K per run',
        'in 2.4M · out 276.0K · cache 796.0K',
        r'Estimated USD: $5.76 (partial: 1 run not reported)',
        runMetricDefinitions['Tokens']!,
        'Estimated USD: ${runMetricDefinitions['Estimated USD']!}',
        '1 excluded: 1 no turns',
      ],
    ]);
    expect(_definitions(html), runMetricDefinitions.values.toList());
  });

  test('S03 rows and the totals row show values, n/a reasons, USD states and links', () async {
    final html = (await fixture.render('/runs/metrics')).body;
    final rows = _rowsByHref(html);
    expect(rows.keys, [
      '/workflows/run-plan',
      '/tasks/task-retry',
      '/tasks/task-notes',
      '/scheduling',
      '/workflows/run-review',
    ]);
    expect(rows['/workflows/run-plan'], [
      'Workflow run implement-plan Started 19 Nov 2026',
      'Cookbook',
      '3',
      'n/a (running)',
      '1.9M / 210.0K / 640.0K',
      r'$4.10 partial',
    ]);
    expect([rows['/tasks/task-retry']![3], rows['/tasks/task-retry']![5]], ['n/a (in review)', r'$1.05']);
    expect(rows['/tasks/task-notes']!.sublist(3), ['7m', 'n/a (no turns)', 'n/a']);
    expect(rows['/scheduling'], [
      'Scheduled run heartbeat Started 10 Nov 2026',
      '',
      'n/a',
      'n/a',
      '4.0K / 2.0K / 0',
      'not reported',
    ]);
    expect(_cell(html, '/scheduling', 'Project'), contains('value-absent'));
    expect(_cell(html, '/scheduling', 'Interventions'), contains('value-absent'));
    expect(rows['/workflows/run-review']!.sublist(2), ['0', '9m', '140.0K / 22.0K / 61.0K', r'$0.61']);
    expect(_totals(html), [
      'Totals · 5 runs',
      '',
      '6 (1 excluded)',
      '16m (3 excluded)',
      '2.4M / 276.0K / 796.0K (1 excluded)',
      r'$5.76 partial',
    ]);
    expect(html, contains("A workflow run's child tasks are summed into their run, not listed."));
    expect(RegExp(r'<td(?![^>]*data-label=)[^>]*>').hasMatch(_table(html)), isFalse, reason: 'every td is labelled');
  });

  test('S04 no provider reported cost, so USD reads "not reported" everywhere and never \$0.00', () async {
    fixture.query.report = noCostReport();
    final html = (await fixture.render('/runs/metrics')).body;
    expect([for (final row in _rowsByHref(html).values) row.last], ['not reported', 'not reported', 'not reported']);
    expect(_totals(html).last, 'not reported');
    expect(_cards(html).last, contains('Estimated USD: not reported'));
    expect(html, isNot(contains(r'$0.00')));
  });

  test('S05 range, project and kind reach the query, and the controls show what was asked', () async {
    final now = fixture.now;
    final last30 = (DateTime(2026, 10, 21, 12), now);
    final cases = <(String, (DateTime, DateTime), String?, RunMetricsKind?, String)>[
      ('/runs/metrics', last30, null, null, 'Last 30 days'),
      ('/runs/metrics?range=7', (DateTime(2026, 11, 13, 12), now), null, null, 'Last 7 days'),
      ('/runs/metrics?range=90', (DateTime(2026, 8, 22, 12), now), null, null, 'Last 90 days'),
      (
        '/runs/metrics?range=custom&from=2026-11-01&to=2026-11-14',
        (DateTime(2026, 11, 1), DateTime(2026, 11, 15).subtract(const Duration(microseconds: 1))),
        null,
        null,
        'Custom',
      ),
      ('/runs/metrics?range=custom', last30, null, null, 'Custom'),
      ('/runs/metrics?project=website&kind=workflow', last30, 'website', .workflow, 'Last 30 days'),
      ('/runs/metrics?range=bogus&project=nope&kind=boss', last30, null, null, 'Last 30 days'),
    ];
    for (final (path, (since, until), projectId, kind, chip) in cases) {
      final html = (await fixture.render(path)).body;
      final filter = fixture.query.filters.last;
      expect(filter.since!.isAtSameMomentAs(since), isTrue, reason: '$path since ${filter.since}');
      expect(filter.until!.isAtSameMomentAs(until), isTrue, reason: '$path until ${filter.until}');
      expect((filter.projectId, filter.kind), (projectId, kind), reason: path);
      expect(_pressedChips(html), [chip], reason: path);
      expect(_selected(html, 'project'), [projectId ?? ''], reason: path);
      expect(_selected(html, 'kind'), [kind?.wireName ?? ''], reason: path);
      expect(_dateInputs(html).isNotEmpty, chip == 'Custom', reason: path);
    }
    expect(fixture.query.filters, hasLength(cases.length));

    expect(_dateInputs((await fixture.render('/runs/metrics?range=custom')).body), {
      'from': '2026-10-21',
      'to': '2026-11-20',
    });
    final html = (await fixture.render('/runs/metrics')).body;
    expect(_countLine(html), '5 runs · 21 Oct – 20 Nov 2026');
    expect(_options(html, 'project'), ['All projects', 'Cookbook', 'Website']);
    expect(_options(html, 'kind'), ['All kinds', 'Tasks', 'Workflow runs', 'Scheduled runs']);
  });

  test('S06 an invalid custom range answers 400 naming From, keeps the filters and never queries', () async {
    for (final (from, to) in const [('2026-13-01', '2026-11-14'), ('2026-11-15', '2026-11-14')]) {
      final response = await fixture.render('/runs/metrics?range=custom&from=$from&to=$to');
      final html = response.body;
      expect(response.status, 400, reason: from);
      expect(
        _text(_match(html, RegExp(r'<div class="banner banner-warning"[^>]*>([\s\S]*?)</div>'))),
        startsWith('400 From '),
      );
      expect(_dateInputs(html), {'from': from, 'to': to});
      expect(_pressedChips(html), ['Custom']);
      expect(html, isNot(contains('run-metrics-card')));
      expect(html, isNot(contains('<table')));
      expect(html, isNot(contains('class="pager"')));
    }
    expect(fixture.query.filters, isEmpty);
  });

  test('S07 the table pages on the server while the cards and totals cover the whole range', () async {
    fixture.query.report = taskReport(60);
    final first = (await fixture.render('/runs/metrics?range=90&kind=task&page=1')).body;
    final third = (await fixture.render('/runs/metrics?range=90&kind=task&page=3')).body;
    final beyond = (await fixture.render('/runs/metrics?range=90&kind=task&page=9')).body;

    String id(int i) => '/tasks/task-${i.toString().padLeft(2, '0')}';
    expect(_rowsByHref(first).keys, [for (var i = 1; i <= 25; i++) id(i)]);
    expect(_rowsByHref(third).keys, [for (var i = 51; i <= 60; i++) id(i)]);
    expect(_rowsByHref(beyond).keys, _rowsByHref(third).keys);
    expect(_pagerLabel(first), 'Page 1 of 3');
    expect(first, contains('<button class="btn btn-ghost" type="button" disabled="">Previous</button>'));
    expect(_pagerLabel(beyond), 'Page 3 of 3');
    expect(
      [for (final card in _cards(first)) card.sublist(0, 3)],
      [
        ['Human interventions', '60', '1.0 per run'],
        ['Start → accepted', '2h 0m', '2m per run'],
        ['Tokens', '60.0K', '1.0K per run'],
      ],
    );
    expect(first, isNot(contains('run-metrics-excluded')), reason: 'no card left a run out');
    for (final html in [third, beyond]) {
      expect(_totals(html).first, 'Totals · 60 runs');
      expect(_cards(html), _cards(first));
    }
    expect(_pagerHrefs(first), ['/runs/metrics?range=90&kind=task&page=2']);
    expect(_pagerHrefs(third), ['/runs/metrics?range=90&kind=task&page=2']);

    final custom = (await fixture.render('/runs/metrics?range=custom&from=2026-09-01&to=2026-11-14&project=website'))
        .body;
    expect(_pagerHrefs(custom), ['/runs/metrics?range=custom&from=2026-09-01&to=2026-11-14&project=website&page=2']);

    fixture.query.report = taskReport(10);
    expect((await fixture.render('/runs/metrics')).body, isNot(contains('class="pager"')));
  });

  test('S08 an empty range keeps the filters and says what to do next', () async {
    fixture.query.report = emptyReport();
    final html = (await fixture.render('/runs/metrics?project=website&kind=task')).body;
    expect(_countLine(html), '0 runs · 21 Oct – 20 Nov 2026');
    expect(_selected(html, 'project'), ['website']);
    final empty = _match(html, RegExp(r'<div class="empty-state">([\s\S]*?)</a>'))!;
    expect(_text(empty), contains('No runs in this range Widen the range or clear the project and kind filters.'));
    expect(empty, contains('href="/runs/metrics?range=90"'));
    expect(_text('$empty</a>'), endsWith('Last 90 days'));
    expect(html, isNot(contains('run-metrics-card')));
    expect(html, isNot(contains('<table')));
  });

  group('S09 Metrics is a tab of Runs', () {
    late PageRegistry registry;

    setUp(() {
      registry = PageRegistry();
      registerSystemDashboardPages(registry, hasTaskService: true, showWorkflows: true, runMetrics: fixture.query);
    });

    test('both pages carry the same header actions and tab bar, and the rail marks Runs on both', () async {
      for (final (path, current) in const [('/runs', 'List'), ('/runs/metrics', 'Metrics')]) {
        final html = (await fixture.render(path, registry: registry)).body;
        expect(_headerActions(html), ['New task', 'Run workflow'], reason: path);
        expect(_tabs(html), [('List', '/runs', current == 'List'), ('Metrics', '/runs/metrics', current == 'Metrics')]);
        expect(_currentWorkEntries(html), ['Runs'], reason: path);
      }
    });

    test('a request swapping the metrics root gets the fragment; a sidebar navigation gets the page', () async {
      final fragment = (await fixture.render(
        '/runs/metrics',
        registry: registry,
        headers: const {'HX-Request': 'true', 'HX-Target': 'div#run-metrics-content'},
      )).body;
      expect(
        fragment,
        startsWith('<div class="content-inner content-inner--wide run-metrics-page" id="run-metrics-content">'),
      );
      expect(fragment, isNot(contains('id="main-content"')));
      expect(_tabs(fragment), hasLength(2));

      final navigation = (await fixture.render(
        '/runs/metrics',
        registry: registry,
        headers: const {'HX-Request': 'true', 'HX-Target': 'main#main-content'},
      )).body;
      expect(navigation, contains('id="main-content"'));
    });

    test('SC02 each request reads the report once and the projects at most once', () async {
      fixture.query.report = taskReport(60);
      await fixture.render('/runs/metrics?range=90&page=2', registry: registry);
      expect(fixture.query.filters, hasLength(1));
      expect(fixture.projects.getAllCalls, 1);
    });
  });
}

final class _StubQuery implements RunMetricsQuery {
  RunMetricsReport report = fiveRowReport();
  final filters = <RunMetricsFilter>[];

  @override
  Future<RunMetricsReport> run(RunMetricsFilter filter) async {
    filters.add(filter);
    return report;
  }
}

final class _CountingProjects extends FakeProjectService {
  new()
    : super(
        projects: [
          for (final MapEntry(key: id, value: name) in fixtureProjects.entries)
            Project(
              id: id,
              name: name,
              remoteUrl: 'https://example.invalid/$id.git',
              localPath: '/projects/$id',
              defaultBranch: 'main',
              status: ProjectStatus.ready,
              createdAt: DateTime.utc(2026, 1, 1),
            ),
        ],
      );

  var getAllCalls = 0;

  @override
  Future<List<Project>> getAll() {
    getAllCalls++;
    return super.getAll();
  }
}

final class _Fixture {
  new() {
    workflows = WorkflowService.lifecycleOnly(
      repository: InMemoryWorkflowRunRepository(),
      taskService: tasks,
      messageService: MessageService(baseDir: p.join(_dir.path, 'sessions')),
      eventBus: _eventBus,
      kvService: KvService(filePath: p.join(_dir.path, 'kv.json')),
      dataDir: _dir.path,
    );
  }

  final _dir = Directory.systemTemp.createTempSync('run_metrics_page_test_');
  final _eventBus = EventBus();
  late final tasks = TaskService(InMemoryTaskRepository(), eventBus: _eventBus);
  late final WorkflowService workflows;
  final query = _StubQuery();
  final projects = _CountingProjects();
  final now = DateTime(2026, 11, 20, 12);

  Future<({int status, String body})> render(
    String path, {
    Map<String, String> headers = const {},
    PageRegistry? registry,
  }) async {
    final page =
        registry?.resolve(Uri.parse(path).path) ?? RunMetricsPage(query: query, showTasks: true, now: () => now);
    final response = await page.handler(
      Request('GET', Uri.parse('http://localhost$path'), headers: headers),
      PageContext(
        sessions: _StubSessionService(),
        taskService: tasks,
        workflowService: workflows,
        projectService: projects,
        sidebarData: () async => _emptySidebarData,
        restartBannerHtml: () => '',
        buildNavItems: ({required String activePage}) => registry?.navItems(activePage: activePage) ?? [],
      ),
    );
    return (status: response.statusCode, body: await response.readAsString());
  }

  Future<void> dispose() async {
    await workflows.dispose();
    await tasks.dispose();
    _dir.deleteSync(recursive: true);
  }
}

class _StubSessionService implements SessionService {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

final _emptySidebarData = (
  main: null,
  dmChannels: <SidebarSession>[],
  groupChannels: <SidebarSession>[],
  activeEntries: <SidebarSession>[],
  archivedEntries: <SidebarSession>[],
  waitingCount: 0,
  showChannels: false,
  tasksEnabled: false,
  activeSessionId: null,
);

/// Each card's visible lines, in order.
List<List<String>> _cards(String html) => [
  for (final card in RegExp(
    r'<div class="card card-metric run-metrics-card">([\s\S]*?)(?=<div class="card card-metric run-metrics-card">|</section>)',
  ).allMatches(html))
    [
      for (final line in RegExp(
        r'<(span|p) class="(?:metric-label|metric-value|run-metrics-per-run|run-metrics-line|run-metrics-def t-caption|run-metrics-excluded t-caption)"[^>]*>([\s\S]*?)</\1>',
      ).allMatches(card[1]!))
        _text(line[2]),
    ],
];

/// Every definition text on the page, without its label.
List<String> _definitions(String html) => [
  for (final definition in RegExp(r'<p class="run-metrics-def[^"]*">[\s\S]*?<span>([^<]*)</span></p>').allMatches(html))
    _text(definition[1]),
];

final _rowPattern = RegExp(r'<tr\b[^>]*>([\s\S]*?)</tr>');
final _cellPattern = RegExp(r'<td\b[^>]*>([\s\S]*?)</td>');
final _hrefPattern = RegExp(r'class="runs-title" href="([^"]*)"');

String _table(String html) => _match(html, RegExp(r'(<table[\s\S]*?</table>)')) ?? '';

Map<String, List<String>> _rowsByHref(String html) => {
  for (final row in _rowPattern.allMatches(_match(html, RegExp(r'<tbody>([\s\S]*?)</tbody>')) ?? ''))
    if (_hrefPattern.firstMatch(row[1]!) case final href?)
      href[1]!: [for (final cell in _cellPattern.allMatches(row[1]!)) _text(cell[1])],
};

String _cell(String html, String href, String label) {
  final row = _rowPattern.allMatches(_table(html)).firstWhere((row) => row[1]!.contains('href="$href"'));
  return RegExp('<td[^>]*data-label="$label"[^>]*>[\\s\\S]*?</td>').firstMatch(row[1]!)![0]!;
}

List<String> _totals(String html) => [
  for (final cell in _cellPattern.allMatches(_match(html, RegExp(r'<tfoot>([\s\S]*?)</tfoot>')) ?? '')) _text(cell[1]),
];

List<String> _pressedChips(String html) => [
  for (final chip in RegExp(
    r'<button[^>]*class="chip"[^>]*aria-pressed="true"[^>]*>([^<]*)</button>',
  ).allMatches(_match(html, RegExp(r'(<form[^>]*run-metrics-filters[\s\S]*?</form>)')) ?? ''))
    _text(chip[1]),
];

String _select(String html, String name) => _match(html, RegExp('(<select[^>]*name="$name"[\\s\\S]*?</select>)')) ?? '';

List<String> _selected(String html, String name) => [
  for (final option in RegExp(r'<option[^>]*value="([^"]*)"[^>]*\bselected\b').allMatches(_select(html, name)))
    option[1]!,
];

List<String> _options(String html, String name) => [
  for (final option in RegExp(r'<option[^>]*>([^<]*)</option>').allMatches(_select(html, name))) _text(option[1]),
];

Map<String, String> _dateInputs(String html) => {
  for (final input in RegExp(r'<input[^>]*type="date"[^>]*name="(\w+)"[^>]*value="([^"]*)"').allMatches(html))
    input[1]!: input[2]!,
};

String? _countLine(String html) => _text(_match(html, RegExp(r'class="run-metrics-count[^"]*"[^>]*>([^<]*)<')));

String? _pagerLabel(String html) => _match(html, RegExp(r'class="pager-label[^"]*">([^<]*)<'));

List<String> _pagerHrefs(String html) => [
  for (final link in RegExp(
    r'<a class="btn btn-ghost"[^>]* href="([^"]*)"',
  ).allMatches(_match(html, RegExp(r'(<nav class="pager"[\s\S]*?</nav>)')) ?? ''))
    link[1]!.replaceAll('&amp;', '&'),
];

List<String> _headerActions(String html) {
  final header = _match(html, RegExp(r'<div class="pagehead-actions">([\s\S]*?)</div>'));
  if (header == null) return const [];
  return [for (final action in RegExp(r'<(?:a|button)\b[^>]*>([^<]*)</(?:a|button)>').allMatches(header)) action[1]!];
}

List<(String, String, bool)> _tabs(String html) => [
  for (final tab in RegExp(
    r'<a class="tab t-label[^"]*" href="([^"]*)"([^>]*)>([^<]*)</a>',
  ).allMatches(_match(html, RegExp(r'(<nav class="tabs" aria-label="Runs views">[\s\S]*?</nav>)')) ?? ''))
    (tab[3]!, tab[1]!, tab[2]!.contains('aria-current="page"')),
];

/// The labels of the Work group entries marked current.
List<String> _currentWorkEntries(String html) {
  final start = html.indexOf('<nav id="sidebar-work-nav"');
  final nav = html.substring(start, html.indexOf('</nav>', start));
  return [
    for (final entry in RegExp(r'<a ([^>]*)>[\s\S]*?class="sidebar-nav-label">([^<]*)<').allMatches(nav))
      if (entry[1]!.contains('aria-current="page"')) entry[2]!,
  ];
}

String? _match(String html, RegExp pattern) => pattern.firstMatch(html)?[1];

String _text(String? markup) => (markup ?? '')
    .replaceAll(RegExp(r'<[^>]+>'), ' ')
    .replaceAll('&middot;', '·')
    .replaceAll('&quot;', '"')
    .replaceAll('&#34;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll('&#x27;', "'")
    .replaceAll('&amp;', '&')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();
