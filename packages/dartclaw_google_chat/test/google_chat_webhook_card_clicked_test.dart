import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart'
    show ChannelActionRoute, ChannelReviewError, ChannelReviewMergeConflict, ChannelReviewResult, ChannelReviewSuccess;
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_google_chat/testing.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeGoogleJwtVerifier;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

Map<String, dynamic> _payload({
  String invokedFunction = 'task_accept',
  Object? parameters = const [
    {'key': 'taskId', 'value': 'task-123'},
  ],
}) {
  return {
    'type': 'CARD_CLICKED',
    'space': {'name': 'spaces/AAAA'},
    'common': {'invokedFunction': invokedFunction, 'parameters': parameters},
    'user': {'name': 'users/123', 'displayName': 'Alice'},
  };
}

Future<Response> _post(GoogleChatWebhookHandler handler, Object payload) {
  return handler.handle(
    Request(
      'POST',
      Uri.parse('http://localhost/integrations/googlechat'),
      headers: const {'authorization': 'Bearer token'},
      body: jsonEncode(payload),
    ),
  );
}

void main() {
  Map<String, Object> privateError(String message) => {
    'text': message,
    'privateMessageViewer': {'name': 'users/123'},
  };
  late GoogleChatWebhookHandler handler;
  late List<(String, String)> reviewCalls;
  late List<(String?, String?)> reviewActors;
  late ChannelReviewResult reviewResult;

  setUp(() {
    reviewCalls = [];
    reviewActors = [];
    reviewResult = const ChannelReviewSuccess(taskTitle: 'Fix login', action: 'accept');
    handler = GoogleChatWebhookHandler(
      channel: GoogleChatChannel(config: const GoogleChatConfig(), restClient: FakeGoogleChatRestClient()),
      jwtVerifier: FakeGoogleJwtVerifier(),
      config: const GoogleChatConfig(),
      reviewHandler:
          (taskId, action, {String? comment, String? channelType, String? senderId, ChannelActionRoute? route}) async {
            reviewCalls.add((taskId, action));
            reviewActors.add((channelType, senderId));
            return reviewResult;
          },
    );
  });

  test('hands the clicking user and the channel to the review handler, for it to gate', () async {
    await _post(handler, _payload());
    await _post(handler, _payload(invokedFunction: 'task_reject'));

    expect(reviewActors, [('googlechat', 'users/123'), ('googlechat', 'users/123')]);
  });

  test('a click carrying no user reaches the review handler with no sender', () async {
    final payload = _payload()..remove('user');
    reviewResult = const ChannelReviewError('Missing sender');

    final response = await _post(handler, payload);

    expect(reviewActors, [('googlechat', null)]);
    expect(await response.readAsString(), '{}');
  });

  test('routes accept button clicks through the review handler', () async {
    final response = await _post(handler, _payload());
    final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;

    expect(reviewCalls, [('task-123', 'accept')]);
    expect(body['cardsV2'], isA<List<dynamic>>());
  });

  test('accepts parameter maps as well as list entries', () async {
    reviewResult = const ChannelReviewSuccess(taskTitle: 'Fix login', action: 'reject');
    final response = await _post(
      handler,
      _payload(invokedFunction: 'task_reject', parameters: const {'taskId': 'task-456'}),
    );
    final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;

    expect(reviewCalls, [('task-456', 'reject')]);
    expect(body['cardsV2'], isA<List<dynamic>>());
  });

  test('ignores malformed parameter entries when a valid taskId is present', () async {
    final response = await _post(
      handler,
      _payload(
        parameters: [
          null,
          const {'key': 123, 'value': 'ignored'},
          const {'key': 'taskId', 'value': 'task-789'},
          const {'key': 'other', 'value': 123},
        ],
      ),
    );
    final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;

    expect(reviewCalls, [('task-789', 'accept')]);
    expect(body['cardsV2'], isA<List<dynamic>>());
  });

  test('task buttons never open or answer a dialog', () async {
    final response = await _post(handler, _payload());
    final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;

    expect(body, isNot(contains('actionResponse')));
    expect(jsonEncode(body), isNot(contains('OPEN_DIALOG')));
  });

  test('a dialog event for an unknown function is ignored', () async {
    final response = await _post(handler, {..._payload(invokedFunction: 'unknown'), 'isDialogEvent': true});

    expect(reviewCalls, isEmpty);
    expect(await response.readAsString(), '{}');
  });

  test('ignores unknown card actions', () async {
    final response = await _post(handler, _payload(invokedFunction: 'unknown'));

    expect(reviewCalls, isEmpty);
    expect(await response.readAsString(), '{}');
  });

  test('returns an error when taskId is missing', () async {
    final response = await _post(handler, _payload(parameters: const []));

    expect(reviewCalls, isEmpty);
    expect(jsonDecode(await response.readAsString()), privateError('Invalid button action: missing task ID.'));
  });

  test('returns an error when parameters are null or malformed', () async {
    final nullResponse = await _post(handler, _payload(parameters: null));
    final malformedResponse = await _post(
      handler,
      _payload(
        parameters: [
          null,
          const {'key': '', 'value': 'task-123'},
          const {'key': 'taskId'},
          const {'key': 'taskId', 'value': 123},
        ],
      ),
    );

    expect(reviewCalls, isEmpty);
    expect(jsonDecode(await nullResponse.readAsString()), privateError('Invalid button action: missing task ID.'));
    expect(jsonDecode(await malformedResponse.readAsString()), privateError('Invalid button action: missing task ID.'));
  });

  test('returns an error when no review handler is configured', () async {
    handler = GoogleChatWebhookHandler(
      channel: GoogleChatChannel(config: const GoogleChatConfig(), restClient: FakeGoogleChatRestClient()),
      jwtVerifier: FakeGoogleJwtVerifier(),
      config: const GoogleChatConfig(),
    );

    final response = await _post(handler, _payload());

    expect(jsonDecode(await response.readAsString()), privateError('Review actions are not available.'));
  });

  test('returns merge conflict cards for conflict results', () async {
    reviewResult = const ChannelReviewMergeConflict(taskTitle: 'Fix login');

    final response = await _post(handler, _payload());
    final body = jsonDecode(await response.readAsString()) as Map<String, dynamic>;
    final cardEntry = ((body['cardsV2'] as List).single as Map<String, dynamic>)['card'] as Map<String, dynamic>;

    expect((cardEntry['header'] as Map<String, dynamic>)['title'], 'Merge Conflict');
    expect(body['privateMessageViewer'], {'name': 'users/123'});
  });

  test('returns plain-text errors for failed reviews', () async {
    reviewResult = const ChannelReviewError('Task task123 is not in review.');

    final response = await _post(handler, _payload());

    expect(jsonDecode(await response.readAsString()), privateError('Task task123 is not in review.'));
  });
}
