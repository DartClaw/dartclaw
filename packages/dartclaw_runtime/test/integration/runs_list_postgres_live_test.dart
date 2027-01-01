@Tags(['integration'])
library;

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/runs/runs_list_query.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show DatabaseWorkflowRunRepository, WorkflowService, WorkflowRun;
import 'package:dartclaw_workflow/testing.dart' show FakeProviderAuthPreflight;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';

const _injectedDsn = 'postgresql://runtime:PostgresProbeSecretX9@injected.invalid/dartclaw';

void main() {
  test('pages compact runs and reads only the selected detail', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final owner = await fixture.open(initialize: true);
    final reader = await fixture.observe();
    final now = DateTime.now().toUtc();
    final db = DatabaseTaskRepository(owner);
    final when = now.subtract(const Duration(minutes: 2));
    await DatabaseWorkflowRunRepository(owner).insert(
      WorkflowRun(
        id: 'shared',
        definitionName: 'Bound workflow',
        status: WorkflowRunStatus.completed,
        startedAt: when,
        updatedAt: now,
        completedAt: now,
      ),
    );
    await PromptJobRunRepository(owner).store(
      PromptJobRun(id: 'shared', jobId: 'daily', startedAt: when, endedAt: now, status: PromptJobRunStatus.completed),
    );
    for (final id in ['shared', 'waiting', 'child']) {
      await db.insert(
        Task(
          id: id,
          title: id,
          description: 'private details',
          status: id == 'waiting' ? TaskStatus.review : TaskStatus.accepted,
          configJson: const {'private': 'secret', 'projectId': 'legacy-project'},
          createdAt: when,
          workflowRunId: id == 'child' ? 'shared' : null,
          stepIndex: id == 'child' ? 0 : null,
        ),
      );
    }
    await reader.execute("UPDATE tasks SET description=repeat('x',100000),worktree_json='{}' WHERE id='child'");
    final seen = <Map<String, Object?>>[];
    final observer = RecordingDatabaseBackend(reader, onRows: seen.addAll);
    final tasks = TaskService(DatabaseTaskRepository(observer), effects: TaskEffects(observer));
    final bus = EventBus();
    addTearDown(bus.dispose);
    final flows = WorkflowService.lifecycleOnly(
      repository: DatabaseWorkflowRunRepository(owner),
      taskService: tasks,
      messageService: MessageService(baseDir: fixture.root.path),
      eventBus: bus,
      kvService: KvService.postgres(observer),
      dataDir: fixture.root.path,
    );
    final query = RunsListQuery(
      tasks: tasks,
      workflows: flows,
      promptJobRuns: PromptJobRunRepository(observer),
      taskEvents: TaskEventService(observer),
    );
    final ids = <String>[];
    for (var i = 1; i <= 5; i++) {
      final result = await query.page(background: true, page: i, pageSize: 1);
      expect(result.total, 5);
      final row = result.rows.single;
      ids.add('${row.kind.name}/${row.id}');
      if (row.id == 'child') expect(row.parentTitle, 'Bound workflow');
      if (row.kind == RunKind.task) expect(row.projectName, 'legacy-project');
    }
    expect(ids, ['task/waiting', 'task/shared', 'task/child', 'workflowRun/shared', 'scheduledRun/shared']);
    expect(
      seen.where(
        (r) => r.containsKey('task_description') || r.containsKey('workflow_worktree_json') || r.containsKey('error'),
      ),
      isEmpty,
    );
    expect(seen.toString(), isNot(contains('secret')));
    await reader.execute(
      """INSERT INTO tasks(id,title,description,type,status,created_at)
      SELECT 'old-'||i,'Older task',repeat('x',10000),'worker','accepted',? FROM generate_series(1,70) n(i)""",
      [when.subtract(const Duration(days: 2)).toIso8601String()],
    );
    seen.clear();
    final page = await query.page(background: true, page: 2, pageSize: 1);
    expect(page.total, 75);
    expect(page.rows.single.id, 'shared');
    expect(seen.where((row) => row.containsKey('task_description') || row.containsKey('config_json')), isEmpty);
    expect((await tasks.get('shared'))!.description, 'private details');
    expect((await tasks.get('shared'))!.configJson['private'], 'secret');
  });
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);

  test('a composed server lists tasks, workflow runs and prompt-job runs from PostgreSQL', () async {
    await withPostgresBackend((backend, _) async {
      final dataDir = Directory.systemTemp.createTempSync('runs_list_live_');
      addTearDown(() => dataDir.deleteSync(recursive: true));
      final runtime = await _build(backend, dataDir);
      try {
        final now = DateTime.now().toUtc();
        final tasks = DatabaseTaskRepository(backend);
        await DatabaseWorkflowRunRepository(backend).insert(
          WorkflowRun(
            id: 'run-live',
            definitionName: 'implement-plan',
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
        await PromptJobRunRepository(backend).store(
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

/// `dartclaw serve` on [backend], which its shutdown closes.
Future<DartclawRuntime> _build(PostgresBackend backend, Directory dataDir) async {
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
    providerAuthPreflight: FakeProviderAuthPreflight(),
  );
}
