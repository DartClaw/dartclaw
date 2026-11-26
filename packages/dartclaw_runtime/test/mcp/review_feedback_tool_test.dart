import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show FeedbackListTool;
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show RecordingReviewFeedbackRepository;
import 'package:test/test.dart';

import 'mcp_test_support.dart';

ReviewFeedback _row(String id, {required DateTime at}) => ReviewFeedback(
  id: id,
  taskId: 'task-$id',
  runId: 'run-1',
  projectId: 'acme',
  resolution: ReviewFeedbackResolution.pushBack,
  text: 'Add a test',
  resolver: const ReviewResolver(kind: ReviewResolverKind.channel, surface: 'googlechat', id: 'users/456'),
  createdAt: at,
);

void main() {
  late RecordingReviewFeedbackRepository feedback;

  setUp(() => feedback = RecordingReviewFeedbackRepository());

  McpProtocolHandler handler({bool withStore = true}) =>
      McpProtocolHandler()..registerTool(FeedbackListTool(feedback: withStore ? feedback : null));

  Future<Map<String, dynamic>> list(Map<String, dynamic> arguments, {bool withStore = true}) async =>
      toolResult(await callTool(handler(withStore: withStore), 'feedback_list', arguments: arguments));

  test('each filter argument reaches the record as its filter field', () async {
    await list({
      'project_id': 'acme',
      'task_id': 'task-1',
      'run_id': 'run-1',
      'step_id': 'plan-approval',
      'resolution': 'push_back',
      'resolver_kind': 'channel',
      'since': '2026-09-01T00:00:00Z',
      'until': '2026-09-02T00:00:00Z',
    });

    final filter = feedback.listed.single.filter;
    expect(
      (
        filter.projectId,
        filter.taskId,
        filter.runId,
        filter.stepId,
        filter.resolution,
        filter.resolverKind,
        filter.since,
        filter.until,
      ),
      (
        'acme',
        'task-1',
        'run-1',
        'plan-approval',
        ReviewFeedbackResolution.pushBack,
        ReviewResolverKind.channel,
        DateTime.utc(2026, 9, 1),
        DateTime.utc(2026, 9, 2),
      ),
    );
  });

  test('rows come back in the record order with the GET /api/feedback keys, bounded by limit', () async {
    feedback.rows = [_row('f2', at: DateTime.utc(2026, 9, 2)), _row('f1', at: DateTime.utc(2026, 9, 1))];

    final all = resultPayload(await list(const {}));
    final one = resultPayload(await list(const {'limit': 1}));

    expect(all['truncated'], isFalse);
    expect((all['feedback'] as List).map((row) => (row as Map)['id']), ['f2', 'f1']);
    expect((all['feedback'] as List).first, {
      'id': 'f2',
      'taskId': 'task-f2',
      'runId': 'run-1',
      'projectId': 'acme',
      'stepId': null,
      'revision': null,
      'resolution': 'push_back',
      'text': 'Add a test',
      'resolver': {'kind': 'channel', 'id': 'users/456', 'displayName': null},
      'surface': 'googlechat',
      'createdAt': '2026-09-02T00:00:00.000Z',
    });
    expect(feedback.listed.first.limit, 51, reason: 'the default limit is 50, read one past it');
    expect((one['feedback'] as List).map((row) => (row as Map)['id']), ['f2']);
    expect(one['truncated'], isTrue);
  });

  test(
    'an unknown resolver kind or a relative time is refused naming the argument, before the record is read',
    () async {
      for (final (arguments, argument) in [
        (const {'resolver_kind': 'boss'}, 'resolver_kind'),
        (const {'since': 'yesterday'}, 'since'),
      ]) {
        final result = await list(arguments);

        expect(result['isError'], isTrue, reason: argument);
        expect(resultPayload(result)['reason'], 'invalid_request', reason: argument);
        expect(resultPayload(result)['message'], startsWith(argument), reason: argument);
      }
      expect(feedback.listed, isEmpty);
    },
  );

  test('a filter matching nothing answers an empty list, not truncated', () async {
    expect(resultPayload(await list(const {'task_id': 'missing'})), {'feedback': <Object?>[], 'truncated': false});
  });

  test('without a feedback store the tool stays listed and says so', () async {
    final tools = handler(withStore: false).toolNames;
    final result = await list(const {}, withStore: false);

    expect(tools, ['feedback_list']);
    expect(result['isError'], isTrue);
    expect(resultPayload(result)['reason'], 'feedback_not_enabled');
  });

  test('the tool is read-classified', () {
    expect(handler().toolAccess, {'feedback_list': McpToolAccess.read});
  });
}
