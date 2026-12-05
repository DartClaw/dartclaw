import 'dart:async';
import 'dart:convert';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/metrics_command.dart';
import 'package:dartclaw_client/dartclaw_client.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show runMetricDefinitions;
import 'package:test/test.dart';

import '../helpers/fake_api_transport.dart';
import '../helpers/fake_exit.dart';

const _report = {
  'since': '2026-11-19T00:00:00.000Z',
  'until': '2026-11-26T00:00:00.000Z',
  'rows': [
    {
      'kind': 'workflow',
      'id': 'run-1',
      'title': 'implement-story',
      'projectId': 'acme',
      'status': 'completed',
      'createdAt': '2026-11-25T11:00:00.000Z',
      'interventions': 1,
      'durationMs': 1800000,
      'tokens': {'input': 4000, 'output': 600, 'cacheRead': 1000, 'cacheWrite': 0},
      'usd': {'state': 'partial', 'estimate': 0.4},
    },
    {
      'kind': 'task',
      'id': 'task-1',
      'title': 'Add retry to sync',
      'projectId': null,
      'status': 'review',
      'createdAt': '2026-11-25T09:59:00.000Z',
      'interventions': 0,
      'durationMs': null,
      'tokens': {'input': 50, 'output': 5, 'cacheRead': 0, 'cacheWrite': 0},
      'usd': {'state': 'not_reported', 'estimate': null},
    },
    {
      'kind': 'prompt_job',
      'id': 'fire-1',
      'title': 'heartbeat',
      'projectId': null,
      'status': 'running',
      'createdAt': '2026-11-25T08:00:00.000Z',
      'interventions': null,
      'durationMs': null,
      'tokens': null,
      'usd': null,
    },
  ],
  'totals': {
    'runs': 3,
    'interventions': {'sum': 1, 'counted': 2, 'excluded': 1},
    'duration': {'sumMs': 1800000, 'meanMs': 1800000, 'counted': 1, 'excluded': 2},
    'tokens': {'input': 4050, 'output': 605, 'cacheRead': 1000, 'cacheWrite': 0, 'counted': 2, 'excluded': 1},
    'usd': {'state': 'partial', 'estimate': 0.4, 'notReported': 1},
  },
};

const _emptyReport = {
  'since': '2026-11-19T00:00:00.000Z',
  'until': '2026-11-26T00:00:00.000Z',
  'rows': <Object>[],
  'totals': {
    'runs': 0,
    'interventions': {'sum': 0, 'counted': 0, 'excluded': 0},
    'duration': {'sumMs': 0, 'meanMs': null, 'counted': 0, 'excluded': 0},
    'tokens': {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0, 'counted': 0, 'excluded': 0},
    'usd': {'state': 'not_reported', 'estimate': null, 'notReported': 0},
  },
};

void main() {
  late FakeApiTransport transport;
  late List<String> output;

  late List<String> errors;

  CommandRunner<void> runnerFor(Map<String, Object?> report, {int status = 200}) {
    transport = FakeApiTransport(sendResponses: [jsonResponse(status, report)]);
    output = [];
    errors = [];
    return CommandRunner<void>('dartclaw', 'test')..addCommand(
      MetricsCommand(
        apiClient: DartclawApiClient(baseUri: Uri.parse('http://localhost:3333'), transport: transport),
        writeLine: output.add,
        stderrLine: errors.add,
        exitFn: fakeExit,
      ),
    );
  }

  test('each flag lands as its query parameter, relative --since as an ISO time', () async {
    final before = DateTime.now().subtract(const Duration(days: 7, seconds: 5));
    await runnerFor(
      _report,
    ).run(['metrics', '--since', '7d', '--until', '2026-11-26T00:00:00Z', '--project', 'acme', '--kind', 'prompt_job']);

    final request = transport.requests.single;
    expect(request.uri.path, '/api/metrics/runs');
    final query = Map.of(request.uri.queryParameters);
    final since = DateTime.parse(query.remove('since')!);
    expect(query, {'until': '2026-11-26T00:00:00.000Z', 'projectId': 'acme', 'kind': 'prompt_job'});
    expect(since.isAfter(before), isTrue);
    expect(since.isBefore(DateTime.now().subtract(const Duration(days: 6))), isTrue);
  });

  test('--workflow sends the definition name as the workflow parameter', () async {
    await runnerFor(_emptyReport).run(['metrics', '--workflow', 'implement-story']);

    expect(transport.requests.single.uri.queryParameters, {'workflow': 'implement-story'});
  });

  test("the server's refusal of --workflow beside another --kind prints on stderr and exits non-zero", () async {
    const message = 'workflow selects workflow runs only and cannot be combined with kind task';
    final runner = runnerFor({
      'error': {
        'code': 'INVALID_PARAM',
        'message': message,
        'details': {'field': 'workflow'},
      },
    }, status: 400);

    await expectLater(
      runner.run(['metrics', '--workflow', 'implement-story', '--kind', 'task']),
      throwsA(isA<FakeExit>().having((exit) => exit.code, 'code', 5)),
    );
    expect(transport.requests.single.uri.queryParameters, {'workflow': 'implement-story', 'kind': 'task'});
    expect(errors, [message]);
    expect(output, isEmpty);
  });

  test('no flags send no filter, leaving the range to the server', () async {
    await runnerFor(_report).run(['metrics']);

    expect(transport.requests.single.uri.queryParameters, isEmpty);
  });

  test('the table carries the documented columns, n/a, partial and not reported, and a totals line', () async {
    await runnerFor(_report).run(['metrics']);

    final header = output.first.trim().split(RegExp(r'\s{2,}'));
    expect(header, [
      'KIND',
      'ID',
      'TITLE',
      'PROJECT',
      'STATUS',
      'CREATED',
      'INTERVENTIONS',
      'TIME',
      'IN_TOKENS',
      'OUT_TOKENS',
      'CACHE_R',
      'CACHE_W',
      'USD',
    ]);
    final [run, task, fire] = [for (final line in output.sublist(1, 4)) line.trim().split(RegExp(r'\s{2,}'))];
    expect(run, [
      'workflow',
      'run-1',
      'implement-story',
      'acme',
      'completed',
      run[5],
      '1',
      '30m',
      '4,000',
      '600',
      '1,000',
      '0',
      r'$0.40 partial',
    ]);
    expect(task.sublist(6), ['0', 'n/a', '50', '5', '0', '0', 'not reported']);
    expect(fire.sublist(6), ['n/a', 'n/a', 'n/a', 'n/a', 'n/a', 'n/a', 'n/a']);
    expect(output[4], isEmpty);
    expect(
      output.last,
      'TOTAL 3 runs  interventions 1 (1 excluded)  time 30m, mean 30m (2 excluded)  '
      r'tokens in/out/cache-r/cache-w 4,050 / 605 / 1,000 / 0 (1 excluded)  USD $0.40 partial (1 not reported)',
    );
    expect(output, hasLength(6));
  });

  test('--json prints the server report', () async {
    await runnerFor(_report).run(['metrics', '--json']);

    expect(jsonDecode(output.join('\n')), _report);
  });

  test('an empty report prints No runs found., totals reading n/a, and an empty rows list with --json', () async {
    await runnerFor(_emptyReport).run(['metrics', '--workflow', 'never-ran']);
    expect(output, [
      'No runs found.',
      '',
      'TOTAL 0 runs  interventions n/a (0 excluded)  time n/a, mean n/a (0 excluded)  '
          'tokens in/out/cache-r/cache-w n/a (0 excluded)  USD n/a (0 not reported)',
    ]);
    expect(errors, isEmpty);

    await runnerFor(_emptyReport).run(['metrics', '--json']);
    expect((jsonDecode(output.join('\n')) as Map)['rows'], isEmpty);
  });

  test('an unknown --kind is a usage error naming the flag and its allowed values, with no request', () async {
    final runner = runnerFor(_report);
    await expectLater(
      runner.run(['metrics', '--kind', 'boss']),
      throwsA(
        isA<UsageException>()
            .having((error) => error.message, 'message', contains('--kind'))
            .having((error) => error.usage, 'usage', contains('[task, workflow, prompt_job]')),
      ),
    );
    expect(transport.requests, isEmpty);
  });

  test('--help prints the definition of every metric', () async {
    final printed = <String>[];
    await runZoned(
      () => runnerFor(_report).run(['metrics', '--help']),
      zoneSpecification: ZoneSpecification(print: (_, _, _, line) => printed.add(line)),
    );

    final help = printed.join('\n');
    expect(runMetricDefinitions, hasLength(4));
    for (final MapEntry(key: metric, value: definition) in runMetricDefinitions.entries) {
      expect(help, contains('$metric: $definition'));
    }
    expect(transport.requests, isEmpty);
  });
}
