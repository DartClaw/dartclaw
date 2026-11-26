import 'package:dartclaw_core/dartclaw_core.dart' show ImprovementProposalRepository, SessionService;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DatabaseBackend;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/templates/sidebar.dart';
import 'package:dartclaw_runtime/src/web/pages/run_metrics_page.dart';
import 'package:dartclaw_runtime/src/improvement/improvement_inbox.dart';
import 'package:dartclaw_runtime/src/web/pages/improvements_page.dart';
import 'package:dartclaw_runtime/src/web/pages/runs_page.dart';
import 'package:dartclaw_runtime/src/web/pages/tasks_page.dart';
import 'package:dartclaw_runtime/src/web/system_pages.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../test_utils.dart';

void main() {
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(resetTemplates);

  group('registerSystemDashboardPages', () {
    test('defaults register the functional pages without duplicating the Knowledge timeline in nav', () {
      final registry = PageRegistry();

      registerSystemDashboardPages(registry);

      expect(registry.pages, hasLength(7));
      expect(_labels(registry), ['Health', 'Settings', 'Memory', 'Knowledge', 'Scheduling', 'Runs']);
      expect(_labels(registry), isNot(contains('Timeline')));
      expect(registry.resolve('/knowledge/timeline'), isNotNull);
      expect(_labels(registry).where((label) => label == 'Settings'), hasLength(1));
    });

    test('all flags false keep Settings and knowledge pages', () {
      final registry = PageRegistry();

      registerSystemDashboardPages(
        registry,
        showHealth: false,
        showMemory: false,
        showScheduling: false,
        showTasks: false,
      );

      expect(registry.pages, hasLength(3));
      expect(_labels(registry), ['Settings', 'Knowledge']);
    });

    test('S12 the task pages register wherever the task service exists, shown or hidden, and never in nav', () {
      for (final showTasks in const [true, false]) {
        final registry = PageRegistry();
        registerSystemDashboardPages(registry, showTasks: showTasks, hasTaskService: true);
        expect(registry.resolve('/tasks'), isA<TasksPage>(), reason: 'showTasks=$showTasks');
        expect(_labels(registry), isNot(contains('Tasks')), reason: 'showTasks=$showTasks');
      }

      final withoutService = PageRegistry();
      registerSystemDashboardPages(withoutService, hasTaskService: false);
      expect(withoutService.resolve('/tasks'), isNull);
    });

    test('S03 the Work group follows the visibility flags, with no Tasks entry under any of them', () {
      List<String> work({required bool showTasks, required bool showWorkflows}) {
        final registry = PageRegistry();
        registerSystemDashboardPages(
          registry,
          showTasks: showTasks,
          hasTaskService: true,
          showWorkflows: showWorkflows,
        );
        final items = registry.navItems(activePage: '');
        expect(items.map((item) => item.label), isNot(contains('Tasks')));
        return [
          for (final item in items)
            if (item.navGroup == 'work') item.label,
        ];
      }

      expect(work(showTasks: false, showWorkflows: true), ['Runs', 'Workflows']);
      expect(work(showTasks: true, showWorkflows: false), ['Runs']);
      expect(work(showTasks: false, showWorkflows: false), isEmpty);
    });

    test('S11 Improvements follows Workflows in the Work group wherever the inbox and the workflow service exist', () {
      final inbox = ImprovementInbox(proposals: ImprovementProposalRepository(_NoBackend()), pullRequests: PrCreator());
      PageRegistry registered({required ImprovementInbox? improvementInbox, required bool showWorkflows}) {
        final registry = PageRegistry();
        registerSystemDashboardPages(
          registry,
          hasTaskService: true,
          showWorkflows: showWorkflows,
          improvementInbox: improvementInbox,
        );
        return registry;
      }

      final shown = registered(improvementInbox: inbox, showWorkflows: true);
      expect(
        [
          for (final item in shown.navItems(activePage: ''))
            if (item.navGroup == 'work') item.label,
        ],
        ['Runs', 'Workflows', 'Improvements'],
      );
      final page = shown.resolve('/improvements');
      expect(page, isA<ImprovementsPage>());
      expect(page!.declaredRoutes.map((route) => '${route.method} ${route.path}'), [
        'GET /improvements/<id>',
        'POST /improvements/<id>/filed',
        'POST /improvements/<id>/applied',
        'POST /improvements/<id>/dismiss',
      ]);

      for (final (improvementInbox, showWorkflows) in [(null, true), (inbox, false)]) {
        final registry = registered(improvementInbox: improvementInbox, showWorkflows: showWorkflows);
        expect(registry.resolve('/improvements'), isNull, reason: 'inbox=$improvementInbox workflows=$showWorkflows');
        expect(_labels(registry), isNot(contains('Improvements')));
      }
    });

    test('showHealth false and showMemory false keep Settings, knowledge pages, Scheduling, and Runs', () {
      final registry = PageRegistry();

      registerSystemDashboardPages(registry, showHealth: false, showMemory: false);

      expect(_labels(registry), containsAll(<String>['Settings', 'Knowledge', 'Scheduling', 'Runs']));
      expect(_labels(registry), isNot(contains('Health')));
      expect(_labels(registry), isNot(contains('Memory')));
    });

    test('Runs is registered with tasks shown or with only workflows, and absent with neither', () async {
      final withTasks = PageRegistry();
      registerSystemDashboardPages(withTasks);
      expect(withTasks.resolve('/runs'), isA<RunsPage>());

      final workflowsOnly = PageRegistry();
      registerSystemDashboardPages(workflowsOnly, showTasks: false, showWorkflows: true);
      expect(workflowsOnly.resolve('/runs'), isA<RunsPage>());
      expect(await _render(withTasks.resolve('/runs')!), contains('hx-get="/tasks/new"'));
      expect(await _render(workflowsOnly.resolve('/runs')!), isNot(contains('/tasks/new')));

      final neither = PageRegistry();
      registerSystemDashboardPages(neither, showTasks: false);
      expect(neither.resolve('/runs'), isNull);
    });

    test(
      'S09 Metrics registers with Runs exactly when a metrics query exists, and Runs then shows its tab bar',
      () async {
        final query = _StubRunMetricsQuery();

        final withQuery = PageRegistry();
        registerSystemDashboardPages(withQuery, runMetrics: query);
        expect(withQuery.resolve('/runs/metrics'), isA<RunMetricsPage>());
        expect(await _render(withQuery.resolve('/runs')!), contains('aria-label="Runs views"'));

        final workflowsOnly = PageRegistry();
        registerSystemDashboardPages(workflowsOnly, showTasks: false, showWorkflows: true, runMetrics: query);
        expect(workflowsOnly.resolve('/runs/metrics'), isA<RunMetricsPage>());

        final withoutQuery = PageRegistry();
        registerSystemDashboardPages(withoutQuery);
        expect(withoutQuery.resolve('/runs/metrics'), isNull);
        expect(await _render(withoutQuery.resolve('/runs')!), isNot(contains('aria-label="Runs views"')));

        final neither = PageRegistry();
        registerSystemDashboardPages(neither, showTasks: false, runMetrics: query);
        expect(neither.resolve('/runs'), isNull);
        expect(neither.resolve('/runs/metrics'), isNull);
      },
    );

    test('Runs registers before Workflows, both in the work group, after the System pages', () {
      final registry = PageRegistry();

      registerSystemDashboardPages(
        registry,
        hasTaskService: true,
        showWorkflows: true,
        runMetrics: _StubRunMetricsQuery(),
      );

      final items = registry.navItems(activePage: '');
      expect(
        [for (final item in items) (item.label, item.navGroup)],
        [
          ('Health', 'system'),
          ('Settings', 'system'),
          ('Memory', 'system'),
          ('Knowledge', 'system'),
          ('Scheduling', 'system'),
          ('Runs', 'work'),
          ('Workflows', 'work'),
        ],
      );
      expect(registry.pages.whereType<RunMetricsPage>(), hasLength(1), reason: 'Metrics is registered');
      expect(registry.pages.whereType<RunMetricsPage>().single, isA<DashboardNavigationExclusion>());
    });

    test('knowledge parent and timeline routes coexist while exact duplicate collides', () {
      final registry = PageRegistry();

      registerSystemDashboardPages(
        registry,
        showHealth: false,
        showMemory: false,
        showScheduling: false,
        showTasks: false,
      );

      expect(registry.resolve('/knowledge'), isNotNull);
      expect(registry.resolve('/knowledge/research'), isNull);
      expect(registry.resolve('/knowledge/timeline'), isNotNull);
      expect(() => registry.register(registry.resolve('/knowledge')!), throwsStateError);
    });

    test('Settings is always present', () {
      final combinations = <Map<String, bool>>[
        {'showHealth': false, 'showMemory': false, 'showScheduling': false, 'showTasks': false},
        {'showHealth': false, 'showMemory': true, 'showScheduling': false, 'showTasks': true},
        {'showHealth': true, 'showMemory': false, 'showScheduling': true, 'showTasks': false},
      ];

      for (final flags in combinations) {
        final registry = PageRegistry();

        registerSystemDashboardPages(
          registry,
          showHealth: flags['showHealth']!,
          showMemory: flags['showMemory']!,
          showScheduling: flags['showScheduling']!,
          showTasks: flags['showTasks']!,
        );

        expect(_labels(registry), contains('Settings'));
      }
    });
  });
}

List<String> _labels(PageRegistry registry) {
  return registry.navItems(activePage: '').map((item) => item.label).toList();
}

Future<String> _render(DashboardPage page) async {
  final response = await page.handler(
    Request('GET', Uri.parse('http://localhost/runs')),
    PageContext(
      sessions: _StubSessionService(),
      sidebarData: () async => (
        main: null,
        dmChannels: <SidebarSession>[],
        groupChannels: <SidebarSession>[],
        activeEntries: <SidebarSession>[],
        archivedEntries: <SidebarSession>[],
        waitingCount: 0,
        showChannels: false,
        tasksEnabled: false,
        activeSessionId: null,
      ),
      restartBannerHtml: () => '',
      buildNavItems: ({required String activePage}) => [],
    ),
  );
  return response.readAsString();
}

final class _StubRunMetricsQuery implements RunMetricsQuery {
  @override
  Future<RunMetricsReport> run(RunMetricsFilter filter) => throw UnimplementedError();
}

class _StubSessionService implements SessionService {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

/// Registration never touches the backend; any call is a test bug.
final class _NoBackend implements DatabaseBackend {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('registration read the proposal backend');
}
