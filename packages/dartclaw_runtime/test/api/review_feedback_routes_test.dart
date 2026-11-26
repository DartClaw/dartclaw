import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  late _RecordingFeedback feedback;
  late Handler handler;

  setUp(() {
    feedback = _RecordingFeedback();
    handler = reviewFeedbackRoutes(feedback).call;
  });

  Future<Response> get(String query) async =>
      handler(Request('GET', Uri.parse('http://localhost/api/feedback?$query')));

  test('an invalid parameter answers 400 INVALID_PARAM naming its field before the record is read', () async {
    for (final (query, field) in [
      ('resolution=maybe', 'resolution'),
      ('resolverKind=boss', 'resolverKind'),
      ('since=notadate', 'since'),
      ('until=notadate', 'until'),
      ('limit=-1', 'limit'),
      ('limit=many', 'limit'),
      ('offset=-3', 'offset'),
    ]) {
      final response = await get(query);
      final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;

      expect(response.statusCode, 400, reason: query);
      expect(body['error']['code'], 'INVALID_PARAM', reason: query);
      expect(body['error']['details'], {'field': field}, reason: query);
      expect(body['error']['message'], startsWith(field), reason: query);
    }
    expect(feedback.calls, isEmpty);
  });

  test('valid parameters reach the record as the matching filter, with the default and capped limit', () async {
    final response = await get(
      'projectId=acme&taskId=t1&runId=r1&stepId=plan-approval&resolution=push_back&resolverKind=admin'
      '&since=2026-09-01T00:00:00Z&until=2026-09-02T00:00:00Z&offset=5',
    );

    expect(response.statusCode, 200);
    final call = feedback.calls.single;
    expect(
      (
        call.filter.projectId,
        call.filter.taskId,
        call.filter.runId,
        call.filter.stepId,
        call.filter.resolution,
        call.filter.resolverKind,
        call.filter.since,
        call.filter.until,
        call.limit,
        call.offset,
      ),
      (
        'acme',
        't1',
        'r1',
        'plan-approval',
        ReviewFeedbackResolution.pushBack,
        ReviewResolverKind.admin,
        DateTime.utc(2026, 9, 1),
        DateTime.utc(2026, 9, 2),
        50,
        5,
      ),
    );

    await get('limit=10000');
    expect(feedback.calls.last.limit, 500);
    await get('');
    final unfiltered = feedback.calls.last.filter;
    expect([unfiltered.projectId, unfiltered.taskId, unfiltered.resolution, unfiltered.since], everyElement(isNull));
  });

  test('rows serialize under the feedback key with the documented fields', () async {
    feedback.rows = [
      ReviewFeedback(
        id: 'f1',
        taskId: 't1',
        runId: 'r1',
        projectId: 'acme',
        resolution: ReviewFeedbackResolution.pushBack,
        text: "Read the project's skills first",
        resolver: const ReviewResolver(kind: ReviewResolverKind.admin, surface: 'web'),
        createdAt: DateTime.utc(2026, 9, 1, 10),
      ),
    ];

    final response = await get('');
    final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;

    expect(response.headers['content-type'], startsWith('application/json'));
    expect(body, {
      'feedback': [
        {
          'id': 'f1',
          'taskId': 't1',
          'runId': 'r1',
          'projectId': 'acme',
          'stepId': null,
          'revision': null,
          'resolution': 'push_back',
          'text': "Read the project's skills first",
          'resolver': {'kind': 'admin', 'id': null, 'displayName': null},
          'surface': 'web',
          'createdAt': '2026-09-01T10:00:00.000Z',
        },
      ],
    });
  });
}

final class _RecordingFeedback implements ReviewFeedbackRepository {
  final calls = <({ReviewFeedbackFilter filter, int limit, int offset})>[];
  List<ReviewFeedback> rows = const [];

  @override
  Future<void> append(ReviewFeedback feedback) => throw UnimplementedError();

  @override
  Future<List<ReviewFeedback>> list(ReviewFeedbackFilter filter, {int limit = 50, int offset = 0}) async {
    calls.add((filter: filter, limit: limit, offset: offset));
    return rows;
  }
}
