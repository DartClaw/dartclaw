import 'dart:convert';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/feedback/feedback_command.dart';
import 'package:dartclaw_cli/src/commands/feedback/feedback_list_command.dart';
import 'package:dartclaw_client/dartclaw_client.dart';
import 'package:test/test.dart';

import '../../helpers/fake_api_transport.dart';

const _row = {
  'id': 'f1',
  'taskId': 'task-1',
  'runId': 'run-1',
  'projectId': 'acme',
  'stepId': null,
  'revision': null,
  'resolution': 'push_back',
  'text': "Read the project's skills first",
  'resolver': {'kind': 'admin', 'id': null, 'displayName': null},
  'surface': 'web',
  'createdAt': '2026-09-01T10:00:00.000Z',
};

void main() {
  late FakeApiTransport transport;
  late List<String> output;

  CommandRunner<void> runnerFor(List<Map<String, Object?>> rows) {
    transport = FakeApiTransport(
      sendResponses: [
        jsonResponse(200, {'feedback': rows}),
      ],
    );
    output = [];
    return CommandRunner<void>('dartclaw', 'test')..addCommand(
      FeedbackListCommand(
        apiClient: DartclawApiClient(baseUri: Uri.parse('http://localhost:3333'), transport: transport),
        writeLine: output.add,
      ),
    );
  }

  test('the feedback group registers list', () {
    expect(FeedbackCommand().subcommands.keys, ['list']);
  });

  test('each flag lands as its query parameter, relative --since as an ISO time', () async {
    final before = DateTime.now().toUtc().subtract(const Duration(hours: 2, seconds: 5));
    await runnerFor(const []).run([
      'list',
      '--project',
      'acme',
      '--task',
      'task-1',
      '--run',
      'run-1',
      '--step',
      'plan-approval',
      '--resolution',
      'push_back',
      '--resolver-kind',
      'admin',
      '--since',
      '2h',
      '--until',
      '2026-09-02T00:00:00Z',
      '--limit',
      '20',
    ]);

    final request = transport.requests.single;
    expect(request.uri.path, '/api/feedback');
    final query = Map.of(request.uri.queryParameters);
    final since = DateTime.parse(query.remove('since')!);
    expect(query, {
      'projectId': 'acme',
      'taskId': 'task-1',
      'runId': 'run-1',
      'stepId': 'plan-approval',
      'resolution': 'push_back',
      'resolverKind': 'admin',
      'until': '2026-09-02T00:00:00.000Z',
      'limit': '20',
    });
    expect(since.isAfter(before), isTrue);
    expect(since.isBefore(DateTime.now()), isTrue);
  });

  test('the table carries the documented columns and each row', () async {
    await runnerFor([_row]).run(['list']);

    final header = output.first.trim().split(RegExp(r'\s{2,}'));
    expect(header, ['CREATED', 'RESOLUTION', 'RESOLVER', 'SURFACE', 'TASK', 'RUN', 'STEP', 'PROJECT', 'TEXT']);
    expect(output, hasLength(2));
    for (final cell in ['push_back', 'admin', 'web', 'acme', "Read the project's skills first"]) {
      expect(output.last, contains(cell));
    }
    expect(transport.requests.single.uri.queryParameters, isEmpty);
  });

  test('--json prints the server list', () async {
    await runnerFor([_row]).run(['list', '--json']);

    expect(jsonDecode(output.join('\n')), [_row]);
  });

  test('no rows prints No feedback found., and an empty list with --json', () async {
    await runnerFor(const []).run(['list']);
    expect(output, ['No feedback found.']);

    await runnerFor(const []).run(['list', '--json']);
    expect(jsonDecode(output.join('\n')), isEmpty);
  });

  test('an unknown --resolver-kind or --resolution is a usage error naming the flag, with no request', () async {
    for (final (flag, allowed) in [
      ('--resolver-kind', '[admin, channel, agent, mcp, system, unknown]'),
      ('--resolution', '[accept, reject, push_back, approved, rejected, changes_requested]'),
    ]) {
      final runner = runnerFor(const []);
      await expectLater(
        runner.run(['list', flag, 'boss']),
        throwsA(
          isA<UsageException>()
              .having((error) => error.message, 'message', contains(flag))
              .having((error) => error.usage, 'usage', contains(allowed)),
        ),
      );
      expect(transport.requests, isEmpty, reason: flag);
    }
  });
}
