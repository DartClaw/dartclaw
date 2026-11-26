import 'package:dartclaw_core/dartclaw_core.dart' show SessionService;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/templates/sidebar.dart';
import 'package:dartclaw_runtime/src/web/pages/runs_page.dart';
import 'package:dartclaw_runtime/src/web/system_pages.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../test_utils.dart';

void main() {
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(resetTemplates);

  group('registerSystemDashboardPages', () {
    test('defaults register all 8 functional pages without duplicating the Knowledge timeline in nav', () {
      final registry = PageRegistry();

      registerSystemDashboardPages(registry);

      expect(registry.pages, hasLength(8));
      expect(
        _labels(registry),
        containsAll(<String>['Health', 'Settings', 'Memory', 'Knowledge', 'Scheduling', 'Tasks', 'Runs']),
      );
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

    test('showTasks false omits Tasks', () {
      final registry = PageRegistry();

      registerSystemDashboardPages(registry, showTasks: false);

      expect(_labels(registry), isNot(contains('Tasks')));
      expect(_labels(registry), isNot(contains('Runs')), reason: 'neither tasks nor workflows are shown');
      expect(_labels(registry), containsAll(<String>['Health', 'Settings', 'Memory', 'Knowledge', 'Scheduling']));
    });

    test('showHealth false and showMemory false keep Settings, knowledge pages, Scheduling, and Tasks', () {
      final registry = PageRegistry();

      registerSystemDashboardPages(registry, showHealth: false, showMemory: false);

      expect(_labels(registry), containsAll(<String>['Settings', 'Knowledge', 'Scheduling', 'Tasks', 'Runs']));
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

    test('Runs registers last, in the work group', () {
      final registry = PageRegistry();

      registerSystemDashboardPages(registry, showWorkflows: true);

      expect(_labels(registry), [
        'Health',
        'Settings',
        'Memory',
        'Knowledge',
        'Scheduling',
        'Tasks',
        'Workflows',
        'Runs',
      ]);
      expect(registry.navItems(activePage: '').singleWhere((item) => item.label == 'Runs').navGroup, 'work');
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
        activeTasks: <SidebarActiveTask>[],
        activeWorkflows: <SidebarActiveWorkflow>[],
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

class _StubSessionService implements SessionService {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}
