@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show DatabaseWorkflowRunRepository, WorkflowRun;
import 'package:dartclaw_workflow/testing.dart' show FakeProviderAuthPreflight;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';

const _injectedDsn = 'postgresql://runtime:PostgresProbeSecretX9@injected.invalid/dartclaw';
const _admin = ReviewResolver(kind: ReviewResolverKind.admin, surface: 'web');
const _slack = ReviewResolver(kind: ReviewResolverKind.channel, surface: 'slack', id: 'U0SENDER');
const _system = ReviewResolver(kind: ReviewResolverKind.system, surface: 'system');

void main() {
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);

  test('a composed server shows the metrics of a task and a workflow run from PostgreSQL on its Metrics tab', () async {
    await withPostgresBackend((backend, namespace) async {
      final dataDir = Directory.systemTemp.createTempSync('run_metrics_page_live_');
      addTearDown(() => dataDir.deleteSync(recursive: true));
      final runtime = await _build(namespace, dataDir);
      try {
        final records = _Records(backend, runtime.kvService);
        final yesterday = DateTime.now().subtract(const Duration(days: 1));
        DateTime at(int hour, int minute) => DateTime(yesterday.year, yesterday.month, yesterday.day, hour, minute);

        await records.task(
          'task-1',
          title: 'Add retry to sync',
          projectId: 'acme',
          createdAt: at(9, 59),
          completedAt: at(10, 40),
          statusEvents: [(at(10, 0), TaskStatus.running), (at(10, 21), TaskStatus.running), (at(10, 40), .accepted)],
        );
        await records.feedback('push-1', taskId: 'task-1', resolver: _admin, at: at(10, 20));
        await records.turn('task-1', 'session-a', (1000, 200, 500, 50), at: at(10, 5), usd: 0.10);
        await records.turn('task-1', 'session-b', (2000, 300, 0, 0), at: at(10, 25), usd: 0.05);

        await DatabaseWorkflowRunRepository(backend).insert(
          WorkflowRun(
            id: 'run-1',
            definitionName: 'implement-story',
            status: WorkflowRunStatus.completed,
            variablesJson: const {'PROJECT': 'acme'},
            startedAt: at(11, 0),
            updatedAt: at(11, 30),
            completedAt: at(11, 30),
          ),
        );
        await records.task('child-1', runId: 'run-1', createdAt: at(11, 1), completedAt: at(11, 20));
        await records.turn('child-1', 'session-c', (4000, 600, 1000, 0), at: at(11, 3), usd: 0.20);
        await records.feedback(
          'gate-1',
          runId: 'run-1',
          stepId: 'plan-approval',
          resolution: .changesRequested,
          resolver: _slack,
          at: at(11, 10),
        );
        await records.feedback(
          'gate-2',
          runId: 'run-1',
          stepId: 'plan-approval',
          resolution: .approved,
          resolver: _slack,
          at: at(11, 15),
        );
        await records.feedback(
          'auto-1',
          taskId: 'child-1',
          runId: 'run-1',
          resolution: .accept,
          resolver: _system,
          at: at(11, 20),
        );

        final list = await _get(runtime, '/runs');
        final tabs = RegExp(r'<nav class="tabs" aria-label="Runs views">([\s\S]*?)</nav>').firstMatch(list)?[1] ?? '';
        expect(RegExp(r'href="/runs/metrics"[^>]*>Metrics</a>').hasMatch(tabs), isTrue, reason: tabs);

        expect(_rows(await _get(runtime, '/runs/metrics')).keys, ['/workflows/run-1', '/tasks/task-1']);

        final html = await _get(runtime, '/runs/metrics?range=7');
        final rows = _rows(html);
        expect(rows.keys, ['/workflows/run-1', '/tasks/task-1'], reason: 'the run first, and no child-task row');
        expect(rows['/workflows/run-1']!.sublist(1), ['acme', '1', '30m', '4.0K / 600 / 1.0K', r'$0.20']);
        expect(rows['/tasks/task-1']!.sublist(1), ['acme', '1', '40m', '3.0K / 500 / 550', r'$0.15']);
        expect(_totals(html), ['Totals · 2 runs', '', '2', '1h 10m', '7.0K / 1.1K / 1.6K', r'$0.35']);
      } finally {
        await runtime.shutdown();
      }
    });
  });
}

final class _Records {
  new(DatabaseBackend backend, this._kv)
    : _tasks = DatabaseTaskRepository(backend),
      _events = TaskEventService(backend),
      _turns = TurnTraceService(backend),
      _feedback = ReviewFeedbackRepository(backend);

  final KvService _kv;
  final DatabaseTaskRepository _tasks;
  final TaskEventService _events;
  final TurnTraceService _turns;
  final ReviewFeedbackRepository _feedback;

  Future<void> task(
    String id, {
    String title = 'Task',
    String? projectId,
    String? runId,
    required DateTime createdAt,
    required DateTime completedAt,
    List<(DateTime, TaskStatus)> statusEvents = const [],
  }) async {
    await _tasks.insert(
      Task(
        id: id,
        title: title,
        description: '',
        status: TaskStatus.accepted,
        projectId: projectId,
        workflowRunId: runId,
        createdAt: createdAt,
        completedAt: completedAt,
      ),
    );
    for (final (i, (time, newStatus)) in statusEvents.indexed) {
      await _events.insert(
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

  /// One turn, and its session's `session_cost:` entry with every turn reporting [usd].
  Future<void> turn(
    String taskId,
    String sessionId,
    (int, int, int, int) tokens, {
    required DateTime at,
    required double usd,
  }) async {
    await _turns.insert(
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
    await _kv.set(
      'session_cost:$sessionId',
      jsonEncode({'turn_count': 1, 'cost_reported_turn_count': 1, 'estimated_cost_usd': usd}),
    );
  }

  Future<void> feedback(
    String id, {
    String? taskId,
    String? runId,
    String? stepId,
    ReviewFeedbackResolution resolution = ReviewFeedbackResolution.pushBack,
    required ReviewResolver resolver,
    required DateTime at,
  }) => _feedback.append(
    ReviewFeedback(
      id: id,
      taskId: taskId,
      runId: runId,
      stepId: stepId,
      resolution: resolution,
      resolver: resolver,
      createdAt: at,
    ),
  );
}

Future<String> _get(DartclawRuntime runtime, String path) async {
  final response = await runtime.server!.handler(
    Request('GET', Uri.parse('http://localhost$path'), headers: const {'host': 'localhost'}),
  );
  final body = await response.readAsString();
  expect(response.statusCode, 200, reason: body);
  return body;
}

final _cellPattern = RegExp(r'<td\b[^>]*>([\s\S]*?)</td>');

/// Each body row's cell texts, keyed by its title link.
Map<String, List<String>> _rows(String html) => {
  for (final row in RegExp(r'<tr\b[^>]*>([\s\S]*?)</tr>').allMatches(_section(html, 'tbody')))
    if (RegExp(r'class="runs-title" href="([^"]*)"').firstMatch(row[1]!) case final href?)
      href[1]!: [for (final cell in _cellPattern.allMatches(row[1]!)) _text(cell[1])],
};

List<String> _totals(String html) => [
  for (final cell in _cellPattern.allMatches(_section(html, 'tfoot'))) _text(cell[1]),
];

String _section(String html, String tag) => RegExp('<$tag>([\\s\\S]*?)</$tag>').firstMatch(html)?[1] ?? '';

String _text(String? markup) => (markup ?? '')
    .replaceAll(RegExp(r'<[^>]+>'), ' ')
    .replaceAll('&middot;', '·')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// `dartclaw serve` on its own backend in [namespace], because shutting it down closes the backend it was given.
Future<DartclawRuntime> _build(String namespace, Directory dataDir) async {
  final uri = Uri.parse(Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!);
  final dsn = uri.replace(queryParameters: {...uri.queryParameters, 'sslmode': 'disable'}).toString();
  final backend = await PostgresBackend.open(dsn: dsn, poolSize: 3, namespace: namespace);
  final config = DartclawConfig(
    agent: const AgentConfig(provider: 'claude'),
    credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'anthropic-key')}),
    providers: ProvidersConfig(
      entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 0)},
    ),
    gateway: const GatewayConfig(authMode: 'none'),
    database: const DatabaseConfig(url: _injectedDsn, urlEnvVars: ['DARTCLAW_TEST_POSTGRES_URL'], poolSize: 3),
    server: ServerConfig(dataDir: dataDir.path, claudeExecutable: Platform.resolvedExecutable),
    scheduling: const SchedulingConfig(heartbeatEnabled: false),
  );
  await seedCanonicalMemory(config.workspaceDir);
  final configFile = File(p.join(dataDir.path, 'dartclaw.yaml'))..writeAsStringSync('# run metrics page probe\n');
  return DartclawRuntime.build(
    config,
    dataDir: dataDir.path,
    port: 0,
    harnessFactory: HarnessFactory()..register('claude', (_) => FakeAgentHarness()),
    taskBackendFactory: (_) async => backend,
    stderrLine: (_) {},
    exitFn: (code) => throw StateError('Unexpected serve exit($code)'),
    resolvedConfigPath: configFile.path,
    messageRedactor: MessageRedactor(),
    resolvedAssets: const ResolvedAssets.embedded(),
    postgresInterlockFactory: () => PostgresInterlock(key: 1000000 + Random.secure().nextInt(1000000000)),
    runWorkflowSkillsBootstrap: false,
    providerAuthPreflight: FakeProviderAuthPreflight(),
  );
}
