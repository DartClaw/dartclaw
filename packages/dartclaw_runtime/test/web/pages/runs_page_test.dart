import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart'
    show
        EventBus,
        KvService,
        MessageService,
        PromptJobRun,
        PromptJobRunStatus,
        RunOrigin,
        SessionService,
        Task,
        TaskEvent,
        TaskEventKind,
        TaskStatus;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show Project, ProjectStatus, WorkflowRunStatus;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show initTemplates, resetTemplates;
import 'package:dartclaw_runtime/src/templates/sidebar.dart';
import 'package:dartclaw_runtime/src/web/dashboard_page.dart';
import 'package:dartclaw_runtime/src/web/page_registry.dart';
import 'package:dartclaw_runtime/src/web/pages/runs_page.dart';
import 'package:dartclaw_runtime/src/web/sidebar_data_builder.dart';
import 'package:dartclaw_runtime/src/web/system_pages.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show
        FakeProjectService,
        InMemoryPromptJobRunRepository,
        InMemorySessionService,
        InMemoryTaskEventService,
        InMemoryTaskRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun;
import 'package:dartclaw_workflow/testing.dart' show InMemoryWorkflowRunRepository;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../runs/counting_run_services_test_support.dart';
import '../../test_utils.dart';

void main() {
  late _Fixture fixture;

  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(resetTemplates);
  setUp(() => fixture = _Fixture());
  tearDown(() => fixture.dispose());

  test('route, title and navGroup read /runs, Runs and work, and the registry accepts it', () {
    final page = RunsPage(showTasks: true);
    expect((page.route, page.title, page.navGroup), ('/runs', 'Runs', 'work'));
    expect((PageRegistry()..register(page)).resolve('/runs'), same(page));
  });

  test('each kind of row carries its cells and its link', () async {
    final now = DateTime.now();
    await fixture.task(
      'task-slack',
      'Add retry to webhook sender',
      TaskStatus.review,
      now.subtract(const Duration(hours: 2)),
      origin: const RunOrigin(surface: 'slack'),
      createdBy: 'Tobias',
      projectId: 'website',
    );
    await fixture.status('task-slack', 'running', now.subtract(const Duration(hours: 1, minutes: 30)));
    await fixture.run(
      'run-story',
      WorkflowRunStatus.awaitingApproval,
      now.subtract(const Duration(hours: 5)),
      origin: const RunOrigin(surface: 'web', starter: 'operator'),
      variables: const {'PROJECT': 'website'},
      context: const {'_approval.pending.stepId': 'plan-approval'},
    );
    final childRan = now.subtract(const Duration(hours: 4));
    await fixture.task(
      'child-billing',
      'Implement: Billing export',
      TaskStatus.accepted,
      now.subtract(const Duration(hours: 4, minutes: 5)),
      workflowRunId: 'run-story',
      completedAt: childRan.add(const Duration(minutes: 31)),
    );
    await fixture.status('child-billing', 'running', childRan);
    final fired = now.subtract(const Duration(minutes: 20));
    await fixture.promptJobRuns.store(
      PromptJobRun(
        id: 'fire-heartbeat',
        jobId: 'heartbeat',
        startedAt: fired,
        endedAt: fired.add(const Duration(seconds: 12)),
        status: PromptJobRunStatus.completed,
      ),
    );
    await fixture.task('task-queued', 'Queued work', TaskStatus.queued, now.subtract(const Duration(minutes: 1)));

    await fixture.promptJobRuns.store(
      PromptJobRun(
        id: 'fire-digest',
        jobId: 'digest',
        startedAt: fired,
        endedAt: fired.add(const Duration(seconds: 12)),
        status: PromptJobRunStatus.completed,
        sessionId: 'cron-digest',
        undelivered: true,
      ),
    );

    final html = await fixture.render('/runs?background=1');
    final rows = _rowsById(html);

    expect(rows['/tasks/task-slack'], [
      'Review',
      'Task Add retry to webhook sender website',
      'Slack',
      'Tobias',
      '2h ago',
      '1h 30m so far',
    ]);
    expect(rows['/workflows/run-story'], [
      'Awaiting approval',
      'Workflow run approval-demo website · approval-demo · step "plan-approval"',
      'Web',
      'operator',
      '5h ago',
      '5h 0m so far',
    ]);
    expect(rows['/tasks/child-billing'], [
      'Completed',
      'Task background Implement: Billing export website · child of "approval-demo"',
      'Web',
      'operator',
      '4h ago',
      '31m',
    ]);
    expect(rows['/sessions/cron-digest']?[1], 'Scheduled run background digest job digest · not delivered');
    expect(rows['/scheduling'], [
      'Completed',
      'Scheduled run background heartbeat job heartbeat',
      'Schedule',
      'scheduler',
      '20m ago',
      '12s',
    ]);
    expect(rows['/tasks/task-queued']![5], '');
    expect(html, contains('<code>heartbeat</code>'));
    expect(_cell(html, '/tasks/task-queued', 'Duration'), contains('value-absent'));
    expect(_cell(html, '/tasks/task-slack', 'Started'), matches(RegExp(r'title="\d{4}-\d\d-\d\dT[^"]+Z"')));
  });

  test('origin badges name every surface, and unrecorded or unlisted origins read Unknown', () async {
    final now = DateTime.now();
    const surfaces = {
      'slack': 'Slack',
      'googlechat': 'Google Chat',
      'whatsapp': 'WhatsApp',
      'signal': 'Signal',
      'web': 'Web',
      'cron': 'Schedule',
      'mcp': 'MCP',
      'cli': 'CLI',
      'api': 'API',
      'github': 'GitHub',
    };
    var minute = 0;
    for (final surface in surfaces.keys) {
      await fixture.task(
        'task-$surface',
        'From $surface',
        TaskStatus.running,
        now.subtract(Duration(minutes: ++minute)),
        origin: RunOrigin(surface: surface),
        createdBy: 'someone',
      );
    }
    await fixture.task('task-none', 'No origin', TaskStatus.failed, now.subtract(Duration(minutes: ++minute)));
    await fixture.task(
      'task-bogus',
      'Old chat origin',
      TaskStatus.failed,
      now.subtract(Duration(minutes: ++minute)),
      rawOrigin: const {'channelType': 'bogus', 'recipientId': 'someone'},
      createdBy: 'someone',
    );
    await fixture.run('run-null', WorkflowRunStatus.failed, now.subtract(Duration(minutes: ++minute)));

    final rows = _rowsById(await fixture.render('/runs'));
    for (final MapEntry(key: surface, value: label) in surfaces.entries) {
      expect(rows['/tasks/task-$surface']![2], label, reason: surface);
    }
    expect(
      [rows['/tasks/task-none']![2], rows['/tasks/task-bogus']![2], rows['/workflows/run-null']![2]],
      ['Unknown', 'Unknown', 'Unknown'],
    );
    expect(_cell(await fixture.render('/runs'), '/tasks/task-none', 'Started by'), contains('value-absent'));

    final failed = _rowsById(await fixture.render('/runs?status=failed'));
    expect(failed.keys, unorderedEquals(['/tasks/task-none', '/tasks/task-bogus', '/workflows/run-null']));
  });

  group('filters', () {
    setUp(() async {
      final now = DateTime.now();
      await fixture.task('task-review', 'Review me', TaskStatus.review, now.subtract(const Duration(hours: 1)));
      await fixture.run('run-approval', WorkflowRunStatus.awaitingApproval, now.subtract(const Duration(hours: 5)));
      await fixture.task(
        'child-review',
        'Child review',
        TaskStatus.review,
        now.subtract(const Duration(minutes: 40)),
        workflowRunId: 'run-approval',
      );
      await fixture.task('task-running', 'Running', TaskStatus.running, now.subtract(const Duration(minutes: 10)));
      await fixture.run('run-failed', WorkflowRunStatus.failed, now.subtract(const Duration(hours: 2)));
      await fixture.task('task-done', 'Done', TaskStatus.accepted, now.subtract(const Duration(days: 3)));
      await fixture.task('task-queued', 'Queued', TaskStatus.queued, now.subtract(const Duration(minutes: 5)));
      await fixture.run('run-cancelled', WorkflowRunStatus.cancelled, now.subtract(const Duration(hours: 6)));
      await fixture.task('task-rejected', 'Rejected', TaskStatus.rejected, now.subtract(const Duration(days: 1)));
    });

    test('waiting rows open the list under their group, the rest follow under All runs', () async {
      for (final path in ['/runs', '/runs?background=1']) {
        final html = await fixture.render(path);
        expect(_groups(html), ['Waiting on you · 3', 'All runs'], reason: path);
        expect(_rowHrefs(html).take(3), ['/tasks/child-review', '/tasks/task-review', '/workflows/run-approval']);
      }
    });

    test('each filter lists its rows under one group named for it, the pressed chip and the waiting count', () async {
      final expected = {
        'running': (group: 'Running', hrefs: ['/tasks/task-queued', '/tasks/task-running'], chip: 'Running'),
        'waiting': (
          group: 'Waiting on you · 3',
          hrefs: ['/tasks/child-review', '/tasks/task-review', '/workflows/run-approval'],
          chip: 'Waiting on you (3)',
        ),
        'failed': (group: 'Failed', hrefs: ['/workflows/run-failed'], chip: 'Failed'),
        'completed': (group: 'Completed', hrefs: ['/tasks/task-done'], chip: 'Completed'),
      };
      for (final MapEntry(key: status, value: want) in expected.entries) {
        final html = await fixture.render('/runs?status=$status');
        expect(_groups(html), [want.group], reason: status);
        expect(_rowHrefs(html), want.hrefs, reason: status);
        expect(_pressedChips(html), [want.chip], reason: status);
        expect(_chipTexts(html), contains('Waiting on you (3)'), reason: status);
      }

      for (final path in ['/runs', '/runs?status=bogus']) {
        final html = await fixture.render(path);
        expect(_pressedChips(html), ['All'], reason: path);
        expect(_chipTexts(html), contains('Waiting on you (3)'), reason: path);
        expect(_rowHrefs(html), containsAll(['/workflows/run-cancelled', '/tasks/task-rejected']), reason: path);
        expect(_cell(html, '/workflows/run-cancelled', 'Status'), contains('status-dot--idle'));
        expect(_cell(html, '/tasks/task-rejected', 'Status'), contains('status-dot--idle'));
      }
    });
  });

  group('interrupted and paused wait on you, queued and pending run', () {
    setUp(() async {
      final now = DateTime.now();
      await fixture.run('run-paused', WorkflowRunStatus.paused, now.subtract(const Duration(days: 2, hours: 1)));
      await fixture.task(
        'child-interrupted',
        'Implement: Billing export',
        TaskStatus.interrupted,
        now.subtract(const Duration(days: 2)),
        workflowRunId: 'run-paused',
      );
      await fixture.task('task-review', 'Review me', TaskStatus.review, now.subtract(const Duration(hours: 1)));
      await fixture.run('run-approval', WorkflowRunStatus.awaitingApproval, now.subtract(const Duration(hours: 5)));
      await fixture.run('run-pending', WorkflowRunStatus.pending, now.subtract(const Duration(minutes: 1)));
      await fixture.task('task-queued', 'Queued', TaskStatus.queued, now.subtract(const Duration(minutes: 5)));
      await fixture.task('task-draft', 'Draft', TaskStatus.draft, now.subtract(const Duration(minutes: 2)));
      await fixture.task('task-rejected', 'Rejected', TaskStatus.rejected, now.subtract(const Duration(days: 1)));
      await fixture.task('task-cancelled', 'Cancelled', TaskStatus.cancelled, now.subtract(const Duration(days: 1)));
      await fixture.run('run-cancelled', WorkflowRunStatus.cancelled, now.subtract(const Duration(hours: 6)));
    });

    test('waiting rows name how they wait and lead the list with the toggle off, in the waiting count', () async {
      final html = await fixture.render('/runs');
      expect(_groups(html), ['Waiting on you · 4', 'All runs']);
      expect(_rowHrefs(html).take(4), [
        '/tasks/task-review',
        '/workflows/run-approval',
        '/tasks/child-interrupted',
        '/workflows/run-paused',
      ]);
      expect(_chipTexts(html), contains('Waiting on you (4)'));
      final rows = _rowsById(html);
      expect(rows['/tasks/task-review']!.first, 'Review');
      expect(rows['/workflows/run-approval']!.first, 'Awaiting approval');
      expect(rows['/tasks/child-interrupted']!.first, 'Interrupted');
      expect(rows['/workflows/run-paused']!.first, 'Paused');
      expect(_cell(html, '/tasks/child-interrupted', 'Status'), contains('status-dot--attention'));
      expect(_cell(html, '/workflows/run-paused', 'Status'), contains('status-dot--attention'));
    });

    test('queued and pending rows read Running under Running; the rest of All keep their own status', () async {
      final running = await fixture.render('/runs?status=running');
      expect(_rowHrefs(running), ['/workflows/run-pending', '/tasks/task-queued']);
      for (final href in ['/workflows/run-pending', '/tasks/task-queued']) {
        expect(_rowsById(running)[href]!.first, 'Running', reason: href);
        expect(_cell(running, href, 'Status'), contains('status-dot--live'), reason: href);
      }

      final all = _rowsById(await fixture.render('/runs'));
      expect(
        {
          for (final href in [
            '/tasks/task-draft',
            '/tasks/task-rejected',
            '/tasks/task-cancelled',
            '/workflows/run-cancelled',
          ])
            href: all[href]!.first,
        },
        {
          '/tasks/task-draft': 'Draft',
          '/tasks/task-rejected': 'Rejected',
          '/tasks/task-cancelled': 'Cancelled',
          '/workflows/run-cancelled': 'Cancelled',
        },
      );
      for (final status in ['running', 'waiting', 'failed', 'completed']) {
        final hrefs = _rowHrefs(await fixture.render('/runs?status=$status'));
        expect(
          hrefs.where((href) => href.contains('draft') || href.contains('cancelled') || href.contains('rejected')),
          isEmpty,
          reason: status,
        );
      }
    });
  });

  group('paging', () {
    setUp(() async {
      final now = DateTime.now();
      for (var index = 1; index <= 60; index++) {
        await fixture.task('task-$index', 'Task $index', TaskStatus.accepted, now.subtract(Duration(minutes: index)));
      }
    });

    test('the pager labels its page, disables Previous on page 1, and keeps the other parameters', () async {
      final first = await fixture.render('/runs');
      expect(_pagerLabel(first), 'Page 1 of 3');
      expect(first, matches(RegExp(r'<button class="btn btn-ghost" type="button" disabled[^>]*>Previous</button>')));
      expect(_text(_match(first, RegExp(r'class="runs-count[^"]*"[^>]*>([^<]*)<'))), '25 of 60 runs');

      final html = await fixture.render('/runs?background=1&status=completed&page=2');
      expect(_pagerLabel(html), 'Page 2 of 3');
      expect(html, contains('href="/runs?status=completed&amp;background=1"'), reason: 'Previous keeps both');
      expect(html, contains('href="/runs?status=completed&amp;background=1&amp;page=3"'), reason: 'Next keeps both');
      expect(_chipHrefs(html), [
        '/runs?background=1&amp;page=2',
        '/runs?status=running&amp;background=1&amp;page=2',
        '/runs?status=waiting&amp;background=1&amp;page=2',
        '/runs?status=failed&amp;background=1&amp;page=2',
        '/runs?status=completed&amp;background=1&amp;page=2',
      ]);
      expect(html, contains('hx-get="/runs?status=completed&amp;page=2"'), reason: 'the toggle keeps status and page');
      expect(_pagerLabel(await fixture.render('/runs?page=9')), 'Page 3 of 3');
    });
  });

  group('empty and no-match states', () {
    test('an empty instance shows No runs yet with New task and no toolbar, table or pager', () async {
      final html = await fixture.render('/runs');
      expect(html, contains('No runs yet'));
      expect(html, contains('Tasks, workflow runs and scheduled runs show up here.'));
      expect(
        _match(html, RegExp(r'class="empty-state"[\s\S]*?(<button[^>]*hx-get="/tasks/new"[^>]*>New task)')),
        isNotNull,
      );
      for (final absent in ['runs-toolbar', '<table', 'class="pager"']) {
        expect(html, isNot(contains(absent)), reason: absent);
      }
    });

    test('an empty filter keeps the toolbar and offers Clear filter', () async {
      await fixture.task('task-running', 'Running', TaskStatus.running, DateTime.now());
      final html = await fixture.render('/runs?status=failed');
      expect(html, contains('runs-toolbar'));
      expect(html, contains('No failed runs.'));
      expect(html, matches(RegExp(r'<a [^>]*href="/runs"[^>]*>Clear filter</a>')));
      expect(_text(_match(html, RegExp(r'class="runs-count[^"]*"[^>]*>([^<]*)<'))), '0 runs');
    });

    test('only background records with the toggle off offer Show background runs', () async {
      await fixture.promptJobRuns.store(
        PromptJobRun(id: 'fire', jobId: 'heartbeat', startedAt: DateTime.now(), status: PromptJobRunStatus.running),
      );
      final html = await fixture.render('/runs');
      expect(html, contains('Only background runs so far.'));
      expect(html, matches(RegExp(r'<a [^>]*href="/runs\?background=1"[^>]*>Show background runs</a>')));
      expect(html, isNot(contains('No runs yet')));
    });
  });

  test('header actions follow the configured entry points, and every page lists only its kinds', () async {
    final now = DateTime.now();
    await fixture.run('run-1', WorkflowRunStatus.running, now.subtract(const Duration(minutes: 9)));
    await fixture.task(
      'child-1',
      'Child',
      TaskStatus.running,
      now.subtract(const Duration(minutes: 8)),
      workflowRunId: 'run-1',
    );
    await fixture.task('task-1', 'Standalone', TaskStatus.running, now.subtract(const Duration(minutes: 7)));

    final both = await fixture.render('/runs');
    expect(_headerActions(both), ['New task', 'Run workflow']);
    expect(both, matches(RegExp(r'hx-get="/tasks/new"\s+hx-target="#new-task-dialog-host"')));
    expect(both, contains('id="new-task-dialog-host"'));
    expect(both, matches(RegExp(r'<a class="btn btn-secondary" href="/workflows"')));

    final tasksOnly = await fixture.render('/runs', workflows: false);
    expect(_headerActions(tasksOnly), ['New task']);
    expect(_rowHrefs(tasksOnly), ['/tasks/task-1']);

    final hidden = await fixture.render('/runs?background=1', showTasks: false);
    expect(_headerActions(hidden), ['Run workflow']);
    expect(_rowHrefs(hidden), ['/tasks/task-1', '/tasks/child-1', '/workflows/run-1']);
  });

  test('every cell is labelled, and only a request swapping #runs-content gets the fragment', () async {
    await fixture.task('task-1', 'One', TaskStatus.running, DateTime.now());
    await fixture.run('run-1', WorkflowRunStatus.awaitingApproval, DateTime.now());

    final full = await fixture.render('/runs');
    final cells = RegExp(r'<td\b[^>]*>').allMatches(full).map((match) => match[0]!).toList();
    expect(cells, isNotEmpty);
    expect(cells.where((cell) => !cell.contains('data-label=')), isEmpty);
    expect(full, contains('class="shell"'));
    expect(full, contains('content-inner--wide'));

    final fragment = await fixture.render(
      '/runs?status=waiting',
      headers: const {'HX-Request': 'true', 'HX-Target': 'div#runs-content'},
    );
    expect(fragment, startsWith('<div class="content-inner content-inner--wide runs-page" id="runs-content">'));
    expect(fragment, isNot(contains('class="shell"')));
    expect(fragment, isNot(contains('<html')));

    final navigation = await fixture.render(
      '/runs',
      headers: const {'HX-Request': 'true', 'HX-Target': 'main#main-content'},
    );
    expect(navigation, contains('id="main-content"'), reason: 'a sidebar navigation selects from the full page');
    final restore = await fixture.render(
      '/runs',
      headers: const {'HX-Request': 'true', 'HX-History-Restore-Request': 'true', 'HX-Target': 'div#runs-content'},
    );
    expect(restore, contains('id="main-content"'), reason: 'a history restore wants the full page');
  });

  group('Work group marking', () {
    late PageRegistry registry;

    setUp(() async {
      registry = PageRegistry();
      registerSystemDashboardPages(registry, hasTaskService: true, showWorkflows: true);
      await fixture.task('task-review', 'Review me', TaskStatus.review, DateTime.now());
      await fixture.run('run-approval', WorkflowRunStatus.awaitingApproval, DateTime.now());
    });

    test(
      'S05 Runs is current on /runs and on a status other than waiting; Waiting on you on waiting, Runs then not',
      () async {
        for (final (path, current) in const [
          ('/runs', 'Runs'),
          ('/runs?status=failed', 'Runs'),
          ('/runs?status=waiting', 'Waiting on you'),
        ]) {
          expect(_currentWorkEntries(await fixture.render(path, registry: registry)), [current], reason: path);
        }
      },
    );

    test('a full page reads tasks and runs once each, the sidebar showing the waiting count the page read', () async {
      final html = await fixture.render(
        '/runs',
        registry: registry,
        sidebar: SidebarDataBuilder(
          sessions: InMemorySessionService(),
          taskService: fixture.tasks,
          workflowService: fixture.workflows,
        ),
      );

      expect(fixture.tasks.listStatuses, [null]);
      expect(fixture.workflows.listStatuses, [null]);
      final workNav = html.substring(html.indexOf('<nav id="sidebar-work-nav"'));
      expect(RegExp(r'<span class="nav-badge"[^>]*>2</span>').hasMatch(workNav), isTrue);
    });

    test('S05 a chip swap carries the Work group out of band with the same marking and the waiting count', () async {
      for (final (path, current) in const [('/runs?status=waiting', 'Waiting on you'), ('/runs', 'Runs')]) {
        final fragment = await fixture.render(
          path,
          registry: registry,
          headers: const {'HX-Request': 'true', 'HX-Target': 'div#runs-content'},
        );
        expect(fragment, startsWith('<div class="content-inner content-inner--wide runs-page" id="runs-content">'));
        final oob = fragment.substring(fragment.indexOf('<nav id="sidebar-work-nav"'));
        expect(oob, contains('hx-swap-oob="true"'), reason: path);
        expect(_currentWorkEntries(oob), [current], reason: path);
        expect(RegExp(r'<span class="nav-badge"[^>]*>2</span>').hasMatch(oob), isTrue, reason: path);
      }
    });
  });
}

final class _Fixture {
  new() {
    workflows = CountingWorkflowService(
      repository: _workflowRuns,
      taskService: tasks,
      messageService: MessageService(baseDir: p.join(_dir.path, 'sessions')),
      eventBus: _eventBus,
      kvService: KvService(filePath: p.join(_dir.path, 'kv.json')),
      dataDir: _dir.path,
    );
  }

  final _dir = Directory.systemTemp.createTempSync('runs_page_test_');
  final _eventBus = EventBus();
  final _taskRepository = InMemoryTaskRepository();
  late final tasks = CountingTaskService(_taskRepository, eventBus: _eventBus);
  final _workflowRuns = InMemoryWorkflowRunRepository();
  late final CountingWorkflowService workflows;
  final promptJobRuns = InMemoryPromptJobRunRepository();
  final _taskEvents = InMemoryTaskEventService();
  final _projects = FakeProjectService(
    projects: [
      Project(
        id: 'website',
        name: 'website',
        remoteUrl: 'https://example.invalid/website.git',
        localPath: '/projects/website',
        defaultBranch: 'main',
        status: ProjectStatus.ready,
        createdAt: DateTime.utc(2026, 1, 1),
      ),
    ],
  );
  var _eventSequence = 0;

  Future<String> render(
    String path, {
    bool showTasks = true,
    bool workflows = true,
    Map<String, String> headers = const {},
    PageRegistry? registry,
    SidebarDataBuilder? sidebar,
  }) async {
    final page = RunsPage(promptJobRuns: promptJobRuns, showTasks: showTasks);
    final response = await page.handler(
      Request('GET', Uri.parse('http://localhost$path'), headers: headers),
      PageContext(
        sessions: _StubSessionService(),
        taskService: tasks,
        workflowService: workflows ? this.workflows : null,
        projectService: _projects,
        taskEventService: _taskEvents,
        sidebar: sidebar,
        sidebarData: () async => _emptySidebarData,
        restartBannerHtml: () => '',
        buildNavItems: ({required String activePage}) => registry?.navItems(activePage: activePage) ?? [],
      ),
    );
    expect(response.statusCode, 200);
    return response.readAsString();
  }

  Future<void> task(
    String id,
    String title,
    TaskStatus status,
    DateTime createdAt, {
    RunOrigin? origin,
    Map<String, Object?>? rawOrigin,
    String? createdBy,
    String? projectId,
    String? workflowRunId,
    DateTime? completedAt,
  }) => _taskRepository.insert(
    Task(
      id: id,
      title: title,
      description: title,
      status: status,
      createdAt: createdAt,
      completedAt: completedAt,
      createdBy: createdBy,
      projectId: projectId,
      workflowRunId: workflowRunId,
      configJson: {'origin': ?(rawOrigin ?? origin?.toJson())},
    ),
  );

  Future<void> run(
    String id,
    WorkflowRunStatus status,
    DateTime startedAt, {
    RunOrigin origin = RunOrigin.unknown,
    Map<String, String> variables = const {},
    Map<String, dynamic> context = const {},
  }) => _workflowRuns.insert(
    WorkflowRun(
      id: id,
      definitionName: 'approval-demo',
      status: status,
      startedAt: startedAt,
      updatedAt: startedAt,
      origin: origin,
      variablesJson: variables,
      contextJson: context,
    ),
  );

  Future<void> status(String taskId, String newStatus, DateTime at) => _taskEvents.insert(
    TaskEvent(
      id: 'event-${_eventSequence++}',
      taskId: taskId,
      timestamp: at,
      kind: TaskEventKind.statusChanged,
      details: {'newStatus': newStatus},
    ),
  );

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

/// The labels of the Work group entries marked current.
List<String> _currentWorkEntries(String html) {
  final start = html.indexOf('<nav id="sidebar-work-nav"');
  final nav = html.substring(start, html.indexOf('</nav>', start));
  return [
    for (final entry in RegExp(r'<a ([^>]*)>[\s\S]*?class="sidebar-nav-label">([^<]*)<').allMatches(nav))
      if (entry[1]!.contains('aria-current="page"')) entry[2]!,
  ];
}

final _rowPattern = RegExp(r'<tr\b[^>]*>([\s\S]*?)</tr>');
final _cellPattern = RegExp(r'<td\b[^>]*>([\s\S]*?)</td>');
final _hrefPattern = RegExp(r'class="runs-title" href="([^"]*)"');

/// Each data row's cell texts, keyed by its title link.
Map<String, List<String>> _rowsById(String html) => {
  for (final row in _rowPattern.allMatches(_tbody(html)))
    if (_hrefPattern.firstMatch(row[1]!) case final href?)
      href[1]!: [for (final cell in _cellPattern.allMatches(row[1]!)) _text(cell[1])],
};

List<String> _rowHrefs(String html) => [for (final match in _hrefPattern.allMatches(_tbody(html))) match[1]!];

List<String> _groups(String html) => [
  for (final row in RegExp(r'<tr class="runs-group">\s*<td[^>]*>([^<]*)</td>').allMatches(html)) _text(row[1]),
];

/// The raw markup of the cell labelled [label] in the row linking to [href].
String _cell(String html, String href, String label) {
  final row = _rowPattern.allMatches(_tbody(html)).firstWhere((row) => row[1]!.contains('href="$href"'));
  return RegExp('<td[^>]*data-label="$label"[^>]*>[\\s\\S]*?</td>').firstMatch(row[1]!)![0]!;
}

List<String> _chipTexts(String html) => [
  for (final chip in RegExp(r'<button[^>]*class="chip"[^>]*>([\s\S]*?)</button>').allMatches(_toolbar(html)))
    _text(chip[1]),
];

List<String> _pressedChips(String html) => [
  for (final chip in RegExp(
    r'<button[^>]*class="chip"[^>]*aria-pressed="true"[^>]*>([\s\S]*?)</button>',
  ).allMatches(_toolbar(html)))
    _text(chip[1]),
];

List<String> _chipHrefs(String html) => [
  for (final chip in RegExp(r'<button[^>]*class="chip"[^>]*hx-get="([^"]*)"').allMatches(_toolbar(html))) chip[1]!,
];

List<String> _headerActions(String html) {
  final header = _match(html, RegExp(r'<div class="pagehead-actions">([\s\S]*?)</div>'));
  if (header == null) return const [];
  return [for (final action in RegExp(r'<(?:a|button)\b[^>]*>([^<]*)</(?:a|button)>').allMatches(header)) action[1]!];
}

String? _pagerLabel(String html) => _match(html, RegExp(r'class="pager-label[^"]*">([^<]*)<'));

String _toolbar(String html) =>
    _match(html, RegExp(r'(<div class="list-toolbar runs-toolbar">[\s\S]*?)<div class="table-wrap">')) ?? '';

String _tbody(String html) => _match(html, RegExp(r'<tbody>([\s\S]*?)</tbody>')) ?? '';

String? _match(String html, RegExp pattern) => pattern.firstMatch(html)?[1];

String _text(String? markup) => (markup ?? '')
    .replaceAll(RegExp(r'<[^>]+>'), ' ')
    .replaceAll('&middot;', '·')
    .replaceAll('&quot;', '"')
    .replaceAll('&#34;', '"')
    .replaceAll('&amp;', '&')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();
