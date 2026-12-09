import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart' show Task;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/observability/run_metrics.dart' show RunMetricsRecords, deriveRunMetrics;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  late _RecordingQuery query;
  late Handler handler;

  setUp(() {
    query = _RecordingQuery();
    handler = runMetricsRoutes(query).call;
  });

  Future<Response> get(String query) async =>
      handler(Request('GET', Uri.parse('http://localhost/api/metrics/runs?$query')));

  test('an invalid parameter answers 400 INVALID_PARAM naming its field before the query runs', () async {
    for (final (params, field) in [
      ('kind=boss', 'kind'),
      ('since=notadate', 'since'),
      ('until=notadate', 'until'),
      ('since=2026-11-20T00:00:00Z&until=2026-11-19T00:00:00Z', 'until'),
    ]) {
      final response = await get(params);
      final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;

      expect(response.statusCode, 400, reason: params);
      expect(body['error']['code'], 'INVALID_PARAM', reason: params);
      expect(body['error']['details'], {'field': field}, reason: params);
      expect(body['error']['message'], startsWith(field), reason: params);
    }
    expect(await get('kind=boss').then((r) => r.readAsString()), contains('task, workflow, prompt_job'));
    expect(query.filters, isEmpty);
  });

  test('a workflow name beside any kind but workflow answers 400 naming workflow before the query runs', () async {
    for (final kind in ['task', 'prompt_job']) {
      final response = await get('workflow=implement-story&kind=$kind');
      final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;

      expect(response.statusCode, 400, reason: kind);
      expect(body['error']['code'], 'INVALID_PARAM', reason: kind);
      expect(body['error']['details'], {'field': 'workflow'}, reason: kind);
      expect(body['error']['message'], allOf(startsWith('workflow'), contains('kind $kind')), reason: kind);
    }
    expect(query.filters, isEmpty);
  });

  test('valid parameters reach the query as the matching filter, absent ones as null', () async {
    for (final (params, filter) in [
      (
        'since=2026-11-19T00:00:00Z&until=2026-11-20T00:00:00Z&projectId=acme&kind=prompt_job',
        RunMetricsFilter(
          since: DateTime.utc(2026, 11, 19),
          until: DateTime.utc(2026, 11, 20),
          projectId: 'acme',
          kind: RunMetricsKind.promptJob,
        ),
      ),
      (
        'since=2026-11-20T00:00:00Z&until=2026-11-20T00:00:00Z',
        RunMetricsFilter(since: DateTime.utc(2026, 11, 20), until: DateTime.utc(2026, 11, 20)),
      ),
      ('kind=workflow', const RunMetricsFilter(kind: RunMetricsKind.workflow)),
      ('workflow=implement-story', const RunMetricsFilter(workflow: 'implement-story')),
      (
        'workflow=implement-story&kind=workflow',
        const RunMetricsFilter(kind: RunMetricsKind.workflow, workflow: 'implement-story'),
      ),
      ('workflow=', const RunMetricsFilter()),
      ('kind=task&projectId=', const RunMetricsFilter(kind: RunMetricsKind.task)),
      ('', const RunMetricsFilter()),
    ]) {
      query.filters.clear();
      final response = await get(params);

      expect(response.statusCode, 200, reason: params);
      expect(query.filters, [filter], reason: params);
    }
  });

  test('the body is the report as JSON', () async {
    final response = await get('');

    expect(response.headers['content-type'], 'application/json; charset=utf-8');
    final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;
    expect(body, jsonDecode(jsonEncode(_report.toJson())));
    expect((body['rows'] as List).single['title'], 'Add retry to sync');
  });

  test('a failing query answers 500 INTERNAL_ERROR', () async {
    query.failure = StateError('database gone');

    final response = await get('');
    final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;

    expect(response.statusCode, 500);
    expect(body['error']['code'], 'INTERNAL_ERROR');
  });
}

final _report = deriveRunMetrics(
  RunMetricsRecords(
    tasks: [Task(id: 'task-1', title: 'Add retry to sync', description: '', createdAt: DateTime.utc(2026, 11, 19, 10))],
  ),
  since: DateTime.utc(2026, 10, 21),
  until: DateTime.utc(2026, 11, 20),
);

final class _RecordingQuery implements RunMetricsQuery {
  final filters = <RunMetricsFilter>[];
  Object? failure;

  @override
  Future<RunMetricsReport> run(RunMetricsFilter filter) async {
    filters.add(filter);
    if (failure case final error?) throw error;
    return _report;
  }
}
