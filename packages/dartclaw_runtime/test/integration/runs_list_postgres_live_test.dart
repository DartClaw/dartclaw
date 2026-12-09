@Tags(['integration'])
library;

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

void main() {
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);

  test('a composed server lists tasks, workflow runs and prompt-job runs from PostgreSQL', () async {
    await withPostgresBackend((backend, namespace) async {
      final dataDir = Directory.systemTemp.createTempSync('runs_list_live_');
      addTearDown(() => dataDir.deleteSync(recursive: true));
      final runtime = await _build(namespace, dataDir);
      try {
        final now = DateTime.now().toUtc();
        final tasks = DatabaseTaskRepository(backend);
        await DatabaseWorkflowRunRepository(backend).insert(
          WorkflowRun(
            id: 'run-live',
            definitionName: 'implement-story',
            status: WorkflowRunStatus.completed,
            startedAt: now.subtract(const Duration(hours: 3)),
            updatedAt: now.subtract(const Duration(hours: 2)),
            completedAt: now.subtract(const Duration(hours: 2)),
            origin: const RunOrigin(surface: 'web', starter: 'operator'),
          ),
        );
        await tasks.insert(
          Task(
            id: 'task-review',
            title: 'Add retry to webhook sender',
            description: 'Retry failed webhook sends.',
            status: TaskStatus.review,
            createdAt: now.subtract(const Duration(hours: 1)),
            createdBy: 'Tobias',
          ),
        );
        await tasks.insert(
          Task(
            id: 'task-child',
            title: 'Implement: Billing export',
            description: 'Implement the export.',
            status: TaskStatus.accepted,
            createdAt: now.subtract(const Duration(hours: 2, minutes: 50)),
            completedAt: now.subtract(const Duration(hours: 2, minutes: 10)),
            workflowRunId: 'run-live',
            stepIndex: 0,
          ),
        );
        await PromptJobRunRepository(backend).insert(
          PromptJobRun(
            id: 'fire-live',
            jobId: 'daily-summary',
            startedAt: now.subtract(const Duration(minutes: 30)),
            endedAt: now.subtract(const Duration(minutes: 29)),
            status: PromptJobRunStatus.failed,
            error: 'Turn failed: provider overloaded',
          ),
        );

        final first = await _get(runtime, '/runs');
        expect(_rowHrefs(first), ['/tasks/task-review', '/workflows/run-live']);
        expect(first, isNot(contains('daily-summary')));

        final background = await _get(runtime, '/runs?background=1');
        expect(_rowHrefs(background), [
          '/tasks/task-review',
          '/scheduling',
          '/tasks/task-child',
          '/workflows/run-live',
        ]);
        expect(background, contains('daily-summary'));
      } finally {
        await runtime.shutdown();
      }
    });
  });
}

Future<String> _get(DartclawRuntime runtime, String path) async {
  final response = await runtime.server!.handler(
    Request('GET', Uri.parse('http://localhost$path'), headers: const {'host': 'localhost'}),
  );
  final body = await response.readAsString();
  expect(response.statusCode, 200, reason: body);
  return body;
}

List<String> _rowHrefs(String html) {
  final tbody = RegExp(r'<tbody>([\s\S]*?)</tbody>').firstMatch(html)?[1] ?? '';
  return [for (final match in RegExp(r'class="runs-title" href="([^"]*)"').allMatches(tbody)) match[1]!];
}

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
  final configFile = File(p.join(dataDir.path, 'dartclaw.yaml'))..writeAsStringSync('# runs list probe\n');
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
