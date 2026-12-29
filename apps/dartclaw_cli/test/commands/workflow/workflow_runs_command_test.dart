import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/workflow/api_workflow_connection.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_runs_command.dart';
import 'package:dartclaw_cli/src/runner.dart';
import 'package:dartclaw_client/dartclaw_client.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show FileExecutionStore, RunOrigin;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DartclawConfig, ServerConfig, WorkflowRunStatus;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show FileWorkflowRunRepository, WorkflowRun;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../helpers/capturing_stdout.dart';
import '../../helpers/fake_api_transport.dart';
import '../../helpers/fake_exit.dart';

void main() {
  late Directory dataDir;
  late DartclawConfig config;
  late List<String> output;

  setUp(() {
    dataDir = Directory.systemTemp.createTempSync('workflow_runs_');
    addTearDown(() => dataDir.deleteSync(recursive: true));
    config = DartclawConfig(server: ServerConfig(dataDir: dataDir.path));
    output = [];
  });

  Future<void> run(List<String> args, {ApiWorkflowConnection? connection}) {
    final command = WorkflowRunsCommand(
      config: config,
      connection: connection,
      writeLine: output.add,
      exitFn: fakeExit,
    );
    return (CommandRunner<void>('dartclaw', 'test')..addCommand(command)).run(['runs', ...args]);
  }

  Future<List<Map<String, dynamic>>> listJson(List<String> args) async {
    output.clear();
    await run([...args, '--json']);
    return (jsonDecode(output.single) as List).cast<Map<String, dynamic>>();
  }

  Future<void> seed(List<WorkflowRun> runs) async {
    final store = await FileExecutionStore.open(config.standaloneExecutionPath);
    try {
      final repository = FileWorkflowRunRepository(store);
      for (final run in runs) {
        await repository.insert(run);
      }
    } finally {
      await store.close();
    }
  }

  // Inserted out of start order, so insertion order cannot pass for newest first.
  final threeRuns = [
    _run('review-21', 'code-review', WorkflowRunStatus.completed, DateTime.utc(2026, 12, 21)),
    _run('plan-22', 'implement-plan', WorkflowRunStatus.running, DateTime.utc(2026, 12, 22)),
    _run('plan-20', 'implement-plan', WorkflowRunStatus.failed, DateTime.utc(2026, 12, 20)),
  ];

  test('standalone runs are listed newest first and filtered', () async {
    await seed(threeRuns);

    final all = await listJson(['--standalone']);
    expect(all.map((run) => run['id']), ['plan-22', 'review-21', 'plan-20']);

    final filtered = await listJson(['--standalone', '--status', 'failed', '--definition', 'implement-plan']);
    expect(filtered.map((run) => run['id']), ['plan-20']);
    expect((await listJson(['--standalone', '--status', 'running'])).single['id'], 'plan-22');
    expect((await listJson(['--standalone', '--definition', 'code-review'])).single['id'], 'review-21');

    output.clear();
    await run(['--standalone']);
    expect(output.first.trim().split(RegExp(r'\s+')), ['ID', 'DEFINITION', 'STATUS', 'STARTED']);
    expect(output.skip(1).map((line) => line.trim().split(RegExp(r'\s+')).take(3)), [
      ['plan-22', 'implement-plan', 'running'],
      ['review-21', 'code-review', 'completed'],
      ['plan-20', 'implement-plan', 'failed'],
    ]);
  });

  test('standalone json entries carry project, variables and origin surface', () async {
    final started = DateTime.utc(2026, 12, 22, 9);
    await seed([
      _run(
        'with-project',
        'implement-plan',
        WorkflowRunStatus.running,
        started,
        variables: {'PROJECT': 'dartclaw', 'FEATURE': 'dev/specs/0.32/s03-x.md'},
      ),
      _run(
        'without-project',
        'local-check',
        WorkflowRunStatus.completed,
        started.subtract(const Duration(days: 1)),
        variables: {'TARGET': 'HEAD'},
      ),
    ]);

    final [withProject, withoutProject] = await listJson(['--standalone']);

    expect(withProject, containsPair('id', 'with-project'));
    expect(withProject, containsPair('definitionName', 'implement-plan'));
    expect(withProject, containsPair('status', 'running'));
    expect(withProject, containsPair('startedAt', '2026-12-22T09:00:00.000Z'));
    expect(withProject, containsPair('updatedAt', '2026-12-22T09:05:00.000Z'));
    expect(withProject, containsPair('project', 'dartclaw'));
    expect(withProject['variablesJson'], containsPair('FEATURE', 'dev/specs/0.32/s03-x.md'));
    expect(withProject['origin'], containsPair('surface', 'cli'));

    expect(withoutProject, containsPair('id', 'without-project'));
    expect(withoutProject, containsPair('project', null));
    expect(withoutProject['variablesJson'], {'TARGET': 'HEAD'});
    expect(withoutProject['origin'], containsPair('surface', 'cli'));
  });

  test('standalone listing of a missing store prints an empty list and creates nothing', () async {
    expect(await listJson(['--standalone']), isEmpty);

    output.clear();
    await run(['--standalone']);
    expect(output, ['No workflow runs found.']);

    expect(dataDir.listSync(), isEmpty);
  });

  test('standalone listing of an unreadable store exits 1', () async {
    final store = File(config.standaloneExecutionPath)..createSync(recursive: true);
    store.writeAsStringSync('{"schemaVersion": 99}');

    await expectLater(run(['--standalone']), throwsA(isA<FakeExit>().having((exit) => exit.code, 'code', 1)));

    expect(output.single, contains('Invalid execution checkpoint'));
    expect(output.single, contains('Unsupported execution checkpoint schema'));
    expect(store.readAsStringSync(), '{"schemaVersion": 99}');
  });

  test('an unknown status filter is a usage error on the standalone listing', () async {
    await expectLater(
      run(['--standalone', '--status', 'runing']),
      throwsA(
        isA<UsageException>().having(
          (error) => error.message,
          'message',
          allOf(
            contains('runing'),
            contains('pending, running, paused, awaitingApproval, completed, failed, cancelled'),
          ),
        ),
      ),
    );
    expect(output, isEmpty);
    expect(dataDir.listSync(), isEmpty);

    final transport = FakeApiTransport(sendResponses: [jsonResponse(200, <Object>[])]);
    await run(['--status', 'runing'], connection: _connection(transport));
    expect(transport.requests.single.uri.queryParameters, {'status': 'runing'});
  });

  test('connected runs sends the filters and prints the server list', () async {
    final serverRuns = [
      {'id': 'server-1', 'definitionName': 'code-review', 'status': 'running', 'serverOnly': true},
    ];
    final transport = FakeApiTransport(sendResponses: [jsonResponse(200, serverRuns)]);

    await run(['--status', 'running', '--definition', 'code-review', '--json'], connection: _connection(transport));

    final request = transport.requests.single;
    expect(request.method, 'GET');
    expect(request.uri.path, '/api/workflows/runs');
    expect(request.uri.queryParameters, {'status': 'running', 'definition': 'code-review'});
    expect(output, [const JsonEncoder.withIndent('  ').convert(serverRuns)]);
    expect(File(config.standaloneExecutionPath).existsSync(), isFalse);
  });

  test('lean runner lists standalone runs with and without the standalone flag', () async {
    await seed(threeRuns);
    final configPath = p.join(dataDir.path, 'dartclaw.yaml');
    File(configPath).writeAsStringSync('data_dir: ${jsonEncode(dataDir.path)}\n');

    for (final flags in [
      ['--json'],
      ['--standalone', '--json'],
    ]) {
      final printed = <String>[];
      await IOOverrides.runZoned(
        () => buildDartclawWorkflowRunner().run(['--config', configPath, 'runs', ...flags]),
        stdout: () => CapturingStdout(printed),
      );
      final runs = (jsonDecode(printed.single) as List).cast<Map<String, dynamic>>();
      expect(runs.map((run) => run['id']), ['plan-22', 'review-21', 'plan-20'], reason: '$flags');
    }
  });
}

ApiWorkflowConnection _connection(FakeApiTransport transport) => ApiWorkflowConnection(
  apiClient: DartclawApiClient(baseUri: Uri.parse('http://localhost:3333'), transport: transport),
);

WorkflowRun _run(
  String id,
  String definitionName,
  WorkflowRunStatus status,
  DateTime startedAt, {
  Map<String, String> variables = const {},
}) => WorkflowRun(
  id: id,
  definitionName: definitionName,
  status: status,
  startedAt: startedAt,
  updatedAt: startedAt.add(const Duration(minutes: 5)),
  variablesJson: variables,
  origin: const RunOrigin(surface: 'cli', starter: 'operator'),
);
