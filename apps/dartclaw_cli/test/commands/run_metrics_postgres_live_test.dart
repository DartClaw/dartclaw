@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/metrics_command.dart';
import 'package:dartclaw_client/dartclaw_client.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show RunMetricsFilter, RunMetricsQuery, runMetricsRoutes;
import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';

import '../../../../packages/dartclaw_core/test/storage/postgres_live_support.dart';
import '../../tool/seed_visual_profile.dart';
import '../helpers/synthetic_runs.dart';

const _admin = ReviewResolver(kind: ReviewResolverKind.admin, surface: 'web');
const _slack = ReviewResolver(kind: ReviewResolverKind.channel, surface: 'slack', id: 'U0SENDER');
const _system = ReviewResolver(kind: ReviewResolverKind.system, surface: 'system');

void main() {
  test('a task and a workflow run are measured end to end from the CLI, as a table and as JSON', () async {
    await _withMetricsStack((stack) async {
      final yesterday = DateTime.now().subtract(const Duration(days: 1));
      DateTime at(int hour, int minute) => DateTime(yesterday.year, yesterday.month, yesterday.day, hour, minute);

      await stack.task(
        'task-1',
        title: 'Add retry to sync',
        projectId: 'acme',
        createdAt: at(9, 59),
        // A push-back moves the task to running again, which overwrites its start.
        startedAt: at(10, 21),
        completedAt: at(10, 40),
        statusEvents: [(at(10, 0), TaskStatus.running), (at(10, 21), TaskStatus.running), (at(10, 40), .accepted)],
      );
      await stack.feedback.append(stack.row('push-1', taskId: 'task-1', resolver: _admin, at: at(10, 20)));
      await stack.turn('task-1', 'session-a', (1000, 200, 500, 50), at: at(10, 5), usdPerTurn: 0.10);
      await stack.turn('task-1', 'session-b', (2000, 300, 0, 0), at: at(10, 25), usdPerTurn: 0.05);

      await stack.run(
        'run-1',
        project: 'acme',
        definition: 'approval-demo',
        startedAt: at(11, 0),
        completedAt: at(11, 30),
      );
      await stack.task('child-1', runId: 'run-1', createdAt: at(11, 1), startedAt: at(11, 2), completedAt: at(11, 20));
      await stack.turn('child-1', 'session-c', (4000, 600, 1000, 0), at: at(11, 3), usdPerTurn: 0.20);
      for (final (id, resolution, resolver, minute) in [
        ('gate-1', ReviewFeedbackResolution.changesRequested, _slack, 10),
        ('gate-2', ReviewFeedbackResolution.approved, _slack, 15),
      ]) {
        await stack.feedback.append(
          stack.row(
            id,
            runId: 'run-1',
            stepId: 'plan-approval',
            resolution: resolution,
            resolver: resolver,
            at: at(11, minute),
          ),
        );
      }
      await stack.feedback.append(
        stack.row('auto-1', taskId: 'child-1', runId: 'run-1', resolution: .accept, resolver: _system, at: at(11, 20)),
      );

      final report = jsonDecode((await stack.cli(['metrics', '--since', '7d', '--json'])).join('\n')) as Map;
      expect(report['rows'], [
        {
          'kind': 'workflow',
          'id': 'run-1',
          'title': 'approval-demo',
          'projectId': 'acme',
          'status': 'completed',
          'createdAt': at(11, 0).toUtc().toIso8601String(),
          'interventions': 1,
          'durationMs': const Duration(minutes: 30).inMilliseconds,
          'tokens': {'input': 4000, 'output': 600, 'cacheRead': 1000, 'cacheWrite': 0},
          'usd': {'state': 'reported', 'estimate': 0.2},
        },
        {
          'kind': 'task',
          'id': 'task-1',
          'title': 'Add retry to sync',
          'projectId': 'acme',
          'status': 'accepted',
          'createdAt': at(9, 59).toUtc().toIso8601String(),
          'interventions': 1,
          'durationMs': const Duration(minutes: 40).inMilliseconds,
          'tokens': {'input': 3000, 'output': 500, 'cacheRead': 500, 'cacheWrite': 50},
          'usd': {'state': 'reported', 'estimate': 0.15},
        },
      ]);
      expect(report['totals'], {
        'runs': 2,
        'interventions': {'sum': 2, 'counted': 2, 'excluded': 0},
        'duration': {
          'sumMs': const Duration(minutes: 70).inMilliseconds,
          'meanMs': const Duration(minutes: 35).inMilliseconds,
          'counted': 2,
          'excluded': 0,
        },
        'tokens': {'input': 7000, 'output': 1100, 'cacheRead': 1500, 'cacheWrite': 50, 'counted': 2, 'excluded': 0},
        'usd': {'state': 'reported', 'estimate': 0.35, 'notReported': 0},
      });

      final table = await stack.cli(['metrics', '--since', '7d']);
      expect(table, hasLength(5));
      expect(table[1].split(RegExp(r'\s{2,}')), [
        'workflow',
        'run-1',
        'approval-demo',
        'acme',
        'completed',
        formatLocalDateTime(at(11, 0).toUtc().toIso8601String()),
        '1',
        '30m',
        '4,000',
        '600',
        '1,000',
        '0',
        r'$0.20',
      ]);
      expect(table[2].split(RegExp(r'\s{2,}')).sublist(6), ['1', '40m', '3,000', '500', '500', '50', r'$0.15']);
      expect(
        table.last,
        'TOTAL 2 runs  interventions 2 (0 excluded)  time 1h 10m, mean 35m (0 excluded)  '
        r'tokens in/out/cache-r/cache-w 7,000 / 1,100 / 1,500 / 50 (0 excluded)  USD $0.35 (0 not reported)',
      );
    });
  });

  test('range, project, kind and workflow filters select the rows, and no match is reported', () async {
    await _withMetricsStack((stack) async {
      final today = DateTime.now();
      DateTime daysAgo(int days, int hour) => DateTime(today.year, today.month, today.day - days, hour);

      await stack.task('task-acme', projectId: 'acme', createdAt: daysAgo(3, 10));
      await stack.task('task-other', projectId: 'other', createdAt: daysAgo(2, 10));
      await stack.task('task-none', createdAt: daysAgo(1, 10));
      await stack.task('task-29d', createdAt: daysAgo(29, 10));
      await stack.task('task-40d', createdAt: daysAgo(40, 10));
      await stack.run('run-acme', project: 'acme', startedAt: daysAgo(2, 11));
      await stack.run('run-other', project: 'other', definition: 'plan-and-implement', startedAt: daysAgo(1, 11));
      await stack.task('child-acme', runId: 'run-acme', projectId: 'acme', createdAt: daysAgo(1, 9));
      await stack.fire('fire-old', startedAt: daysAgo(3, 12));
      await stack.fire('fire-new', startedAt: daysAgo(1, 12));

      Future<List<String>> ids(List<String> args) async {
        final report = jsonDecode((await stack.cli(['metrics', ...args, '--json'])).join('\n')) as Map;
        return [for (final row in report['rows'] as List) (row as Map)['id'] as String];
      }

      final unbounded = jsonDecode((await stack.cli(['metrics', '--json'])).join('\n')) as Map;
      final since = DateTime.parse(unbounded['since'] as String);
      final until = DateTime.parse(unbounded['until'] as String);
      expect(until.difference(since), const Duration(days: 30));
      expect(DateTime.now().difference(until).abs(), lessThan(const Duration(minutes: 1)));
      expect(await ids([]), [
        'fire-new',
        'run-other',
        'task-none',
        'run-acme',
        'task-other',
        'fire-old',
        'task-acme',
        'task-29d',
      ]);

      final from = daysAgo(2, 10).toUtc().toIso8601String();
      final to = daysAgo(1, 11).toUtc().toIso8601String();
      expect(await ids(['--since', from, '--until', to]), ['run-other', 'task-none', 'run-acme', 'task-other']);
      expect(await ids(['--project', 'acme']), ['run-acme', 'task-acme']);
      expect(await ids(['--kind', 'task']), ['task-none', 'task-other', 'task-acme', 'task-29d']);
      expect(await ids(['--kind', 'workflow']), ['run-other', 'run-acme']);
      expect(await ids(['--kind', 'prompt_job']), ['fire-new', 'fire-old']);
      expect(await ids(['--workflow', 'implement-plan']), ['run-acme']);
      expect(await ids(['--workflow', 'plan-and-implement', '--kind', 'workflow']), ['run-other']);

      final none = ['--project', 'acme', '--kind', 'prompt_job'];
      final table = await stack.cli(['metrics', ...none]);
      expect(table.first, 'No runs found.');
      expect(table.last, startsWith('TOTAL 0 runs  interventions n/a (0 excluded)'));
      final empty = jsonDecode((await stack.cli(['metrics', ...none, '--json'])).join('\n')) as Map;
      expect(empty['rows'], isEmpty);
      expect((empty['totals'] as Map)['runs'], 0);
    });
  });

  test('a range compares instants, whatever the zone the server stores local times in', () async {
    await _withMetricsStack((stack) async {
      final day = DateTime.now().toUtc().subtract(const Duration(days: 1));
      DateTime utc(int hour, int minute) => DateTime.utc(day.year, day.month, day.day, hour, minute);

      // Stored as local text without an offset, as every task is.
      await stack.task('task-1', status: TaskStatus.review, createdAt: utc(8, 30).toLocal());
      await stack.feedback.append(stack.row('push-1', taskId: 'task-1', resolver: _admin, at: utc(8, 45)));
      await stack.fire('fire-1', startedAt: utc(8, 50));

      Future<List<(String, Object?)>> rows(DateTime from, DateTime to) async {
        final report = jsonDecode(
          (await stack.cli(['metrics', '--since', from.toIso8601String(), '--until', to.toIso8601String(), '--json']))
              .join('\n'),
        ) as Map;
        return [
          for (final row in (report['rows'] as List).cast<Map<String, dynamic>>())
            (row['id'] as String, row['interventions']),
        ];
      }

      expect(await rows(utc(8, 0), utc(9, 0)), [('fire-1', null), ('task-1', 1)]);
      expect(await rows(utc(9, 0), utc(10, 0)), isEmpty);
    });
  });

  test(
    'a fire sharing its session with a fire outside the range reads USD not reported; its own session reports',
    () async {
      await _withMetricsStack((stack) async {
        final now = DateTime.now();
        await stack.fire('fire-before', startedAt: now.subtract(const Duration(days: 40)), sessionId: 'cron-shared');
        await stack.fire('fire-shared', startedAt: now.subtract(const Duration(days: 2)), sessionId: 'cron-shared');
        await stack.fire('fire-own', startedAt: now.subtract(const Duration(days: 1)), sessionId: 'cron-own');
        await stack.sessionCost('cron-shared', turns: 2, usd: 0.06);
        await stack.sessionCost('cron-own', turns: 1, usd: 0.02);

        final report = (await stack.query.run(RunMetricsFilter(until: now))).toJson();
        expect(
          {for (final row in (report['rows'] as List).cast<Map<String, Object?>>()) row['id']: row['usd']},
          {
            'fire-own': {'state': 'reported', 'estimate': 0.02},
            'fire-shared': {'state': 'not_reported', 'estimate': null},
          },
        );
      });
    },
  );

  test('the query stays within the page budget at 1,000 runs', () async {
    await _withMetricsStack((stack) async {
      final runner = (await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_cli/src/runner.dart')))!;
      final profiles = p.normalize(p.join(p.dirname(p.fromUri(runner)), '../../../../dev/testing/profiles'));
      // The parts of the launcher's data directory the seed reads.
      final dataDir = await Directory.systemTemp.createTemp('dartclaw-visual-data-');
      addTearDown(() => dataDir.delete(recursive: true));
      await Link(p.join(dataDir.path, 'tasks')).create(p.join(profiles, 'visual', 'data', 'tasks'));
      final custom = await Directory(p.join(dataDir.path, 'workflows', 'custom')).create(recursive: true);
      await File(p.join(profiles, 'shared-workflows', 'approval-demo.yaml'))
          .copy(p.join(custom.path, 'approval-demo.yaml'));
      final now = DateTime.now();
      await seedVisualProfile(backend: stack.backend, dataDir: dataDir.path, now: now);
      await writeSyntheticRuns(stack.backend, count: 1000, from: now.subtract(const Duration(days: 21)), to: now);

      final filter = RunMetricsFilter(since: now.subtract(const Duration(days: 30)), until: now);
      final first = await stack.query.run(filter);
      expect(first.rows.where((row) => row.id.startsWith('synthetic-run-')), hasLength(1000));
      final timings = <Duration>[];
      for (var i = 0; i < 20; i++) {
        final watch = Stopwatch()..start();
        await stack.query.run(filter);
        timings.add(watch.elapsed);
      }
      timings.sort();
      final p95 = timings[(timings.length * 0.95).ceil() - 1];
      printOnFailure('query timings: ${timings.map((t) => t.inMilliseconds).toList()} ms');
      expect(p95, lessThan(const Duration(milliseconds: 500)), reason: 'p95 ${p95.inMilliseconds} ms');
    });
  });
}

Future<void> _withMetricsStack(Future<void> Function(_MetricsStack stack) body) =>
    withPostgresBackend((backend, namespace) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: namespace);
      final kvDir = await Directory.systemTemp.createTemp('dartclaw-run-metrics-');
      final kv = KvService(filePath: p.join(kvDir.path, 'kv.json'));
      final stack = _MetricsStack(backend: backend, kv: kv);
      final server = await shelf_io.serve(runMetricsRoutes(stack.query).call, InternetAddress.loopbackIPv4, 0);
      stack.server = Uri.parse('http://${server.address.host}:${server.port}');
      try {
        await body(stack);
      } finally {
        await server.close(force: true);
        await kv.dispose();
        await kvDir.delete(recursive: true);
      }
    });

final class _MetricsStack {
  new({required this.backend, required this.kv})
    : tasks = DatabaseTaskRepository(backend),
      runs = DatabaseWorkflowRunRepository(backend),
      promptJobRuns = PromptJobRunRepository(backend),
      events = TaskEventService(backend),
      turns = TurnTraceService(backend),
      feedback = ReviewFeedbackRepository(backend);

  final PostgresBackend backend;
  final KvService kv;
  final DatabaseTaskRepository tasks;
  final DatabaseWorkflowRunRepository runs;
  final PromptJobRunRepository promptJobRuns;
  final TaskEventService events;
  final TurnTraceService turns;
  final ReviewFeedbackRepository feedback;
  late final Uri server;

  late final query = RunMetricsQuery(
    tasks: tasks,
    runs: runs,
    promptJobRuns: promptJobRuns,
    taskEvents: events,
    turns: turns,
    feedback: feedback,
    kv: kv,
  );

  Future<void> task(
    String id, {
    String title = 'Task',
    TaskStatus status = TaskStatus.accepted,
    String? projectId,
    String? runId,
    required DateTime createdAt,
    DateTime? startedAt,
    DateTime? completedAt,
    List<(DateTime, TaskStatus)> statusEvents = const [],
  }) async {
    await tasks.insert(
      Task(
        id: id,
        title: title,
        description: '',
        status: status,
        projectId: projectId,
        workflowRunId: runId,
        createdAt: createdAt,
        startedAt: startedAt,
        completedAt: completedAt,
      ),
    );
    for (final (i, (time, newStatus)) in statusEvents.indexed) {
      await events.insert(
        TaskEvent(
          id: '$id-status-$i',
          taskId: id,
          timestamp: time,
          kind: TaskEventKind.statusChanged,
          details: {'oldStatus': 'queued', 'newStatus': newStatus.name, 'trigger': 'system'},
        ),
      );
    }
  }

  Future<void> run(
    String id, {
    String? project,
    String definition = 'implement-plan',
    required DateTime startedAt,
    DateTime? completedAt,
  }) => runs.insert(
    WorkflowRun(
      id: id,
      definitionName: definition,
      status: completedAt == null ? WorkflowRunStatus.running : WorkflowRunStatus.completed,
      variablesJson: {'PROJECT': ?project},
      startedAt: startedAt,
      updatedAt: completedAt ?? startedAt,
      completedAt: completedAt,
    ),
  );

  Future<void> fire(String id, {required DateTime startedAt, String? sessionId}) => promptJobRuns.insert(
    PromptJobRun(
      id: id,
      jobId: 'daily-summary',
      startedAt: startedAt,
      endedAt: startedAt.add(const Duration(seconds: 30)),
      status: PromptJobRunStatus.completed,
      sessionId: sessionId,
      inputTokens: 100,
    ),
  );

  /// Records [sessionId]'s cost entry with every one of its [turns] turns reporting [usd] in all.
  Future<void> sessionCost(String sessionId, {required int turns, required double usd}) => kv.set(
    'session_cost:$sessionId',
    jsonEncode({'turn_count': turns, 'cost_reported_turn_count': turns, 'estimated_cost_usd': usd}),
  );

  /// Inserts one turn; [usdPerTurn] also records its session's cost entry with every turn reported.
  Future<void> turn(
    String taskId,
    String sessionId,
    (int, int, int, int) tokens, {
    required DateTime at,
    double? usdPerTurn,
  }) async {
    await turns.insert(
      TurnTrace(
        id: '$taskId-$sessionId',
        sessionId: sessionId,
        taskId: taskId,
        provider: 'claude',
        startedAt: at,
        endedAt: at.add(const Duration(seconds: 30)),
        inputTokens: tokens.$1,
        outputTokens: tokens.$2,
        cacheReadTokens: tokens.$3,
        cacheWriteTokens: tokens.$4,
      ),
    );
    if (usdPerTurn != null) {
      await kv.set(
        'session_cost:$sessionId',
        jsonEncode({'turn_count': 1, 'cost_reported_turn_count': 1, 'estimated_cost_usd': usdPerTurn}),
      );
    }
  }

  ReviewFeedback row(
    String id, {
    String? taskId,
    String? runId,
    String? stepId,
    ReviewFeedbackResolution resolution = ReviewFeedbackResolution.pushBack,
    required ReviewResolver resolver,
    required DateTime at,
  }) => ReviewFeedback(
    id: id,
    taskId: taskId,
    runId: runId,
    stepId: stepId,
    resolution: resolution,
    resolver: resolver,
    createdAt: at,
  );

  /// Runs `dartclaw <args>` against the loopback API through a real client.
  Future<List<String>> cli(List<String> args) async {
    final output = <String>[];
    await (CommandRunner<void>('dartclaw', 'test')..addCommand(
          MetricsCommand(
            apiClient: DartclawApiClient(baseUri: server),
            writeLine: output.add,
          ),
        ))
        .run(args);
    return output;
  }
}
