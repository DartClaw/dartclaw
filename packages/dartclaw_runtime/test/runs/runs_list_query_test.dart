import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart'
    show
        EventBus,
        KvService,
        MessageService,
        PromptJobRun,
        PromptJobRunStatus,
        RunOrigin,
        Task,
        TaskEvent,
        TaskEventKind,
        TaskEventService,
        TaskStatus;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show Project, ProjectStatus, WorkflowRunStatus;
import 'package:dartclaw_runtime/src/runs/run_status_bucket.dart';
import 'package:dartclaw_runtime/src/runs/runs_list_query.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show FakeProjectService, InMemoryPromptJobRunRepository, InMemoryTaskEventService, InMemoryTaskRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun;
import 'package:dartclaw_workflow/testing.dart' show InMemoryWorkflowRunRepository;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'counting_run_services_test_support.dart';

final _now = DateTime.utc(2026, 11, 26, 12);

DateTime _ago(Duration elapsed) => _now.subtract(elapsed);

void main() {
  late _Fixture fixture;

  setUp(() => fixture = _Fixture());
  tearDown(() => fixture.dispose());

  group('waiting rows first', () {
    setUp(() => fixture.seedScenarioRows());

    test(
      'open both renderings, child task in review included, and no other child task shows with the toggle off',
      () async {
        final off = await fixture.query.page();
        expect(_ids(off), [
          'child-review',
          'task-review',
          'run-approval',
          'task-running',
          'run-failed',
          'task-completed',
        ]);
        final on = await fixture.query.page(background: true);
        expect(_ids(on), [
          'child-review',
          'task-review',
          'run-approval',
          'task-running',
          'run-failed',
          'child-completed',
          'task-completed',
        ]);
        expect(off.waitingCount, 3);
        expect(on.waitingCount, 3);
        expect(await fixture.query.waitingCount(), 3);
      },
    );
  });

  test('waitingCount reads only the waiting statuses, never an unfiltered list', () async {
    await fixture.seedScenarioRows();

    expect(await fixture.query.waitingCount(), 3);
    expect(fixture.tasks.listStatuses, waitingOnYouTaskStatuses.toList());
    expect(fixture.workflows.listStatuses, waitingOnYouWorkflowRunStatuses.toList());
  });

  group('status filters', () {
    setUp(() async {
      await fixture.seedScenarioRows();
      await fixture.task('task-queued', TaskStatus.queued, _ago(const Duration(minutes: 5)));
      await fixture.task('task-rejected', TaskStatus.rejected, _ago(const Duration(days: 1)));
      await fixture.run('run-cancelled', WorkflowRunStatus.cancelled, _ago(const Duration(hours: 6)));
    });

    test('each filter selects exactly the rows of its bucket, and waitingCount holds under every filter', () async {
      final expected = <RunStatusBucket?, List<String>>{
        RunStatusBucket.running: ['task-queued', 'task-running'],
        RunStatusBucket.waitingOnYou: ['child-review', 'task-review', 'run-approval'],
        RunStatusBucket.failed: ['run-failed'],
        RunStatusBucket.completed: ['task-completed'],
        null: [
          'child-review',
          'task-review',
          'run-approval',
          'task-queued',
          'task-running',
          'run-failed',
          'run-cancelled',
          'task-rejected',
          'task-completed',
        ],
      };
      for (final MapEntry(key: status, value: ids) in expected.entries) {
        for (final background in [false, true]) {
          final page = await fixture.query.page(status: status, background: background);
          final withChild = background && (status == null || status == RunStatusBucket.completed);
          expect(
            _ids(page),
            withChild ? _withChildCompleted(ids) : ids,
            reason: '${status?.name ?? 'all'}, background $background',
          );
          expect(page.waitingCount, 3, reason: '${status?.name ?? 'all'}, background $background');
        }
      }
    });
  });

  group('interrupted and paused wait on you, queued and pending run', () {
    setUp(() async {
      await fixture.seedScenarioRows();
      await fixture.run('run-paused', WorkflowRunStatus.paused, _ago(const Duration(days: 2, hours: 1)));
      await fixture.task(
        'child-interrupted',
        TaskStatus.interrupted,
        _ago(const Duration(days: 2)),
        workflowRunId: 'run-paused',
      );
      await fixture.run('run-pending', WorkflowRunStatus.pending, _ago(const Duration(minutes: 1)));
      await fixture.task('task-queued', TaskStatus.queued, _ago(const Duration(minutes: 5)));
      await fixture.task('task-draft', TaskStatus.draft, _ago(const Duration(minutes: 2)));
      await fixture.task('task-rejected', TaskStatus.rejected, _ago(const Duration(days: 1)));
      await fixture.task('task-cancelled', TaskStatus.cancelled, _ago(const Duration(days: 1, hours: 1)));
      await fixture.run('run-cancelled', WorkflowRunStatus.cancelled, _ago(const Duration(hours: 6)));
    });

    const waiting = ['child-review', 'task-review', 'run-approval', 'child-interrupted', 'run-paused'];

    test('the interrupted child task and the paused run sort first with the toggle off and count as waiting', () async {
      final off = await fixture.query.page();
      expect(_ids(off), [
        ...waiting,
        'run-pending',
        'task-draft',
        'task-queued',
        'task-running',
        'run-failed',
        'run-cancelled',
        'task-rejected',
        'task-cancelled',
        'task-completed',
      ]);
      expect(off.waitingCount, 5);
      expect(await fixture.query.waitingCount(), 5);
    });

    test('queued and pending list under Running; draft, rejected and cancelled only with no filter', () async {
      const unbucketed = ['task-draft', 'run-cancelled', 'task-rejected', 'task-cancelled'];
      final expected = <RunStatusBucket, List<String>>{
        RunStatusBucket.running: ['run-pending', 'task-queued', 'task-running'],
        RunStatusBucket.waitingOnYou: waiting,
        RunStatusBucket.failed: ['run-failed'],
        RunStatusBucket.completed: ['task-completed'],
      };
      for (final MapEntry(key: status, value: ids) in expected.entries) {
        final page = await fixture.query.page(status: status);
        expect(_ids(page), ids, reason: status.name);
        expect(_ids(page), isNot(anyOf(unbucketed.map(contains).toList())), reason: status.name);
        expect(page.waitingCount, 5, reason: status.name);
      }
      expect(_ids(await fixture.query.page()), containsAll(unbucketed));
    });
  });

  group('server paging', () {
    setUp(() async {
      for (var index = 1; index <= 60; index++) {
        await fixture.task('task-$index', TaskStatus.accepted, _ago(Duration(minutes: index * 10)));
      }
      for (var index = 1; index <= 520; index++) {
        await fixture.promptJobRuns.store(
          PromptJobRun(
            id: 'fire-${index.toString().padLeft(3, '0')}',
            jobId: 'heartbeat',
            startedAt: _ago(Duration(minutes: index)),
            endedAt: _ago(Duration(minutes: index)).add(const Duration(seconds: 12)),
            status: PromptJobRunStatus.completed,
          ),
        );
      }
    });

    test('pages hold 25 newest rows and clamp past the last page', () async {
      final first = await fixture.query.page();
      expect((first.page, first.pageCount, first.total), (1, 3, 60));
      expect(_ids(first), [for (var index = 1; index <= 25; index++) 'task-$index']);

      final third = await fixture.query.page(page: 3);
      expect(_ids(third), [for (var index = 51; index <= 60; index++) 'task-$index']);

      final clamped = await fixture.query.page(page: 9);
      expect(clamped.page, 3);
      expect(_ids(clamped), _ids(third));
      expect((await fixture.query.page(page: 0)).page, 1);
      expect(fixture.promptJobRuns.listCalls, isEmpty, reason: 'the toggle is off');
    });

    test('a background page merges both kinds newest first across the 500-row chunk boundary', () async {
      final all = [
        for (var index = 1; index <= 60; index++) (id: 'task-$index', at: _ago(Duration(minutes: index * 10))),
        for (var index = 1; index <= 520; index++)
          (id: 'fire-${index.toString().padLeft(3, '0')}', at: _ago(Duration(minutes: index))),
      ]..sort((a, b) => b.at != a.at ? b.at.compareTo(a.at) : b.id.compareTo(a.id));

      final page = await fixture.query.page(status: RunStatusBucket.completed, background: true, page: 21);

      expect((page.page, page.pageCount, page.total), (21, 24, 580));
      expect(_ids(page), [for (final row in all.sublist(500, 525)) row.id]);
      expect(fixture.promptJobRuns.listCalls.length, lessThanOrEqualTo(2), reason: 'ceil(525 / 500) chunks');
      expect(
        fixture.promptJobRuns.listCalls.map((call) => call.filter.status),
        everyElement(PromptJobRunStatus.completed),
      );
    });
  });

  group('row fields', () {
    test(
      'a task duration runs from its first move to running, so far while in review, absent when it never ran',
      () async {
        await fixture.task('in-review', TaskStatus.review, _ago(const Duration(hours: 2)), createdBy: 'Tobias');
        await fixture.status('in-review', 'running', _ago(const Duration(minutes: 90)));
        await fixture.status('in-review', 'review', _ago(const Duration(minutes: 60)));
        await fixture.status('in-review', 'queued', _ago(const Duration(minutes: 50)));
        await fixture.status('in-review', 'running', _ago(const Duration(minutes: 45)));
        await fixture.task(
          'accepted',
          TaskStatus.accepted,
          _ago(const Duration(hours: 3)),
          completedAt: _ago(const Duration(minutes: 29)),
        );
        await fixture.status('accepted', 'running', _ago(const Duration(hours: 1)));
        await fixture.task('never-ran', TaskStatus.queued, _ago(const Duration(minutes: 1)));

        final rows = _byId(await fixture.query.page());
        expect((rows['in-review']!.duration, rows['in-review']!.ongoing), (const Duration(minutes: 90), true));
        expect(rows['in-review']!.startedAt, _ago(const Duration(hours: 2)), reason: 'Started stays on createdAt');
        expect(rows['in-review']!.starter, 'Tobias');
        expect((rows['accepted']!.duration, rows['accepted']!.ongoing), (const Duration(minutes: 31), false));
        expect(rows['never-ran']!.duration, isNull);

        final withoutEvents = _byId(await RunsListQuery(tasks: fixture.tasks, now: () => _now).page());
        expect(withoutEvents.values.map((row) => row.duration), everyElement(isNull));
      },
    );

    test('run and scheduled-run durations, and a finished record with no end has none', () async {
      await fixture.run('awaiting', WorkflowRunStatus.awaitingApproval, _ago(const Duration(hours: 5)));
      await fixture.run(
        'done',
        WorkflowRunStatus.completed,
        _ago(const Duration(hours: 2)),
        completedAt: _ago(const Duration(hours: 2)).add(const Duration(minutes: 3, seconds: 10)),
      );
      await fixture.run('failed-no-end', WorkflowRunStatus.failed, _ago(const Duration(hours: 1)));
      for (final (id, status, endedAfter) in [
        ('fire-done', PromptJobRunStatus.completed, const Duration(seconds: 12)),
        ('fire-running', PromptJobRunStatus.running, null),
        ('fire-cut-off', PromptJobRunStatus.failed, null),
      ]) {
        final started = _ago(const Duration(minutes: 30));
        await fixture.promptJobRuns.store(
          PromptJobRun(
            id: id,
            jobId: 'heartbeat',
            startedAt: started,
            endedAt: endedAfter == null ? null : started.add(endedAfter),
            status: status,
          ),
        );
      }

      final rows = _byId(await fixture.query.page(background: true));
      expect((rows['awaiting']!.duration, rows['awaiting']!.ongoing), (const Duration(hours: 5), true));
      expect((rows['done']!.duration, rows['done']!.ongoing), (const Duration(minutes: 3, seconds: 10), false));
      expect(rows['failed-no-end']!.duration, isNull);
      expect((rows['fire-done']!.duration, rows['fire-done']!.ongoing), (const Duration(seconds: 12), false));
      expect((rows['fire-running']!.duration, rows['fire-running']!.ongoing), (const Duration(minutes: 30), true));
      expect(rows['fire-cut-off']!.duration, isNull);
      final fire = rows['fire-done']!;
      expect(
        (fire.kind, fire.title, fire.href, fire.origin.surface, fire.starter, fire.background),
        (RunKind.scheduledRun, 'heartbeat', '/scheduling', 'cron', 'scheduler', true),
      );
    });

    test(
      'a child task reads origin and starter from its run, and unknown with no starter once the run is gone',
      () async {
        await fixture.run(
          'run-1',
          WorkflowRunStatus.running,
          _ago(const Duration(hours: 1)),
          origin: const RunOrigin(surface: 'web', starter: 'operator'),
          variables: const {'PROJECT': 'website'},
        );
        await fixture.task('child', TaskStatus.running, _ago(const Duration(minutes: 30)), workflowRunId: 'run-1');
        await fixture.task('orphan', TaskStatus.running, _ago(const Duration(minutes: 20)), workflowRunId: 'gone');

        final rows = _byId(await fixture.query.page(background: true));
        final child = rows['child']!;
        expect(
          (child.origin.surface, child.starter, child.parentTitle, child.projectName, child.background),
          ('web', 'operator', 'approval-demo', 'website', true),
        );
        final orphan = rows['orphan']!;
        expect((orphan.origin, orphan.starter, orphan.parentTitle), (RunOrigin.unknown, null, null));
        expect(rows['run-1']!.projectName, 'website');
      },
    );

    test('a scheduled run opens the conversation that holds its result and says when nobody received it', () async {
      for (final (id, sessionId, undelivered) in [('heard', 'cron-1', false), ('unheard', 'cron/2', true)]) {
        await fixture.promptJobRuns.store(
          PromptJobRun(
            id: id,
            jobId: 'digest',
            startedAt: _now,
            status: PromptJobRunStatus.completed,
            sessionId: sessionId,
            undelivered: undelivered,
          ),
        );
      }
      final page = await RunsListQuery(promptJobRuns: fixture.promptJobRuns).page(background: true);
      expect(page.rows.map((row) => (row.href, row.undelivered)), [
        ('/sessions/cron%2F2', true),
        ('/sessions/cron-1', false),
      ]);
    });

    test('an absent service contributes no rows and no error', () async {
      final nothing = await RunsListQuery().page(background: true);
      expect(nothing.rows, isEmpty);
      expect((nothing.total, nothing.pageCount, nothing.hasAnyRecord), (0, 1, false));

      await fixture.run('run-only', WorkflowRunStatus.completed, _ago(const Duration(hours: 1)));
      final runsOnly = await RunsListQuery(workflows: fixture.workflows).page(background: true);
      expect(_ids(runsOnly), ['run-only']);
      expect(runsOnly.hasAnyRecord, isTrue);

      await fixture.promptJobRuns.store(
        PromptJobRun(id: 'fire', jobId: 'heartbeat', startedAt: _now, status: PromptJobRunStatus.running),
      );
      final promptOnly = await RunsListQuery(promptJobRuns: fixture.promptJobRuns).page();
      expect(promptOnly.rows, isEmpty);
      expect(promptOnly.hasAnyRecord, isTrue, reason: 'background-only records exist');
    });
  });

  test('each source is read once per page, and first-running times once over exactly the page\'s tasks', () async {
    for (var index = 1; index <= 30; index++) {
      await fixture.task('task-$index', TaskStatus.accepted, _ago(Duration(minutes: index)));
    }
    await fixture.run('run-1', WorkflowRunStatus.completed, _ago(const Duration(seconds: 30)));

    await fixture.query.page(background: true);

    expect(fixture.tasks.listCalls, 1);
    expect(fixture.workflows.listCalls, 1);
    expect(fixture.projects.getAllCalls, 1);
    expect(fixture.taskEvents.firstRunningCalls, [
      [for (var index = 1; index <= 24; index++) 'task-$index'],
    ]);
    expect(fixture.promptJobRuns.countCalls, hasLength(1));
    expect(fixture.promptJobRuns.listCalls, isEmpty, reason: 'no prompt-job run exists to page');
  });
}

List<String> _ids(RunsListPage page) => [for (final row in page.rows) row.id];

Map<String, RunsListRow> _byId(RunsListPage page) => {for (final row in page.rows) row.id: row};

/// [ids] with the completed child task at its place in the newest-first order, 4 hours old.
List<String> _withChildCompleted(List<String> ids) {
  final copy = [...ids];
  copy.insert(copy.indexWhere((id) => id == 'run-cancelled' || id == 'task-completed'), 'child-completed');
  return copy;
}

final class _Fixture {
  new() {
    final eventBus = EventBus();
    tasks = CountingTaskService(InMemoryTaskRepository(), eventBus: eventBus);
    workflows = CountingWorkflowService(
      repository: _workflowRuns,
      taskService: tasks,
      messageService: MessageService(baseDir: p.join(_dir.path, 'sessions')),
      eventBus: eventBus,
      kvService: KvService(filePath: p.join(_dir.path, 'kv.json')),
      dataDir: _dir.path,
    );
    query = RunsListQuery(
      tasks: tasks,
      workflows: workflows,
      promptJobRuns: promptJobRuns,
      projects: projects,
      taskEvents: taskEvents,
      now: () => _now,
    );
  }

  final _dir = Directory.systemTemp.createTempSync('runs_list_query_');
  final _workflowRuns = InMemoryWorkflowRunRepository();
  late final CountingTaskService tasks;
  late final CountingWorkflowService workflows;
  final promptJobRuns = InMemoryPromptJobRunRepository();
  final projects = _CountingProjectService();
  final taskEvents = _RecordingTaskEventService();
  late final RunsListQuery query;
  var _eventSequence = 0;

  Future<void> task(
    String id,
    TaskStatus status,
    DateTime createdAt, {
    String? workflowRunId,
    String? createdBy,
    DateTime? completedAt,
  }) => tasks.repository.insert(
    Task(
      id: id,
      title: 'Task $id',
      description: 'Task $id',
      status: status,
      createdAt: createdAt,
      completedAt: completedAt,
      createdBy: createdBy,
      workflowRunId: workflowRunId,
    ),
  );

  Future<void> run(
    String id,
    WorkflowRunStatus status,
    DateTime startedAt, {
    DateTime? completedAt,
    RunOrigin origin = RunOrigin.unknown,
    Map<String, String> variables = const {},
  }) => _workflowRuns.insert(
    WorkflowRun(
      id: id,
      definitionName: 'approval-demo',
      status: status,
      startedAt: startedAt,
      updatedAt: startedAt,
      completedAt: completedAt,
      origin: origin,
      variablesJson: variables,
    ),
  );

  Future<void> status(String taskId, String newStatus, DateTime at) => taskEvents.insert(
    TaskEvent(
      id: 'event-${_eventSequence++}',
      taskId: taskId,
      timestamp: at,
      kind: TaskEventKind.statusChanged,
      details: {'newStatus': newStatus},
    ),
  );

  /// The rows of the waiting-first scenario: three waiting rows, then running, failed and completed rows from
  /// 10 minutes to 3 days old, and one completed child task.
  Future<void> seedScenarioRows() async {
    await task('task-review', TaskStatus.review, _ago(const Duration(hours: 1)));
    await run('run-approval', WorkflowRunStatus.awaitingApproval, _ago(const Duration(hours: 5)));
    await task('child-review', TaskStatus.review, _ago(const Duration(minutes: 40)), workflowRunId: 'run-approval');
    await task('task-running', TaskStatus.running, _ago(const Duration(minutes: 10)));
    await run('run-failed', WorkflowRunStatus.failed, _ago(const Duration(hours: 2)));
    await task('child-completed', TaskStatus.accepted, _ago(const Duration(hours: 4)), workflowRunId: 'run-approval');
    await task('task-completed', TaskStatus.accepted, _ago(const Duration(days: 3)));
  }

  Future<void> dispose() async {
    await workflows.dispose();
    await tasks.dispose();
    _dir.deleteSync(recursive: true);
  }
}

final class _CountingProjectService extends FakeProjectService {
  new()
    : super(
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

  var getAllCalls = 0;

  @override
  Future<List<Project>> getAll() {
    getAllCalls++;
    return super.getAll();
  }
}

final class _RecordingTaskEventService implements TaskEventService {
  final _inner = InMemoryTaskEventService();
  final firstRunningCalls = <List<String>>[];

  @override
  Future<void> insert(TaskEvent event) => _inner.insert(event);

  @override
  Future<List<TaskEvent>> listForTask(String taskId, {TaskEventKind? kind, int? limit}) =>
      _inner.listForTask(taskId, kind: kind, limit: limit);

  @override
  Future<int> countForTask(String taskId, {TaskEventKind? kind}) => _inner.countForTask(taskId, kind: kind);

  @override
  Future<Map<String, DateTime>> firstRunningTimes(Iterable<String> taskIds) {
    firstRunningCalls.add(taskIds.toList());
    return _inner.firstRunningTimes(taskIds);
  }

  @override
  Future<List<TaskEvent>> listByKind(TaskEventKind kind, {String? detailsContaining}) =>
      _inner.listByKind(kind, detailsContaining: detailsContaining);
}
