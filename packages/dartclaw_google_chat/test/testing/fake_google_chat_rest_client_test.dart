import 'package:dartclaw_google_chat/testing.dart';
import 'package:test/test.dart';

void main() {
  group('FakeGoogleChatRestClient', () {
    test('answers a threaded card send instead of letting it reach the real client', () async {
      final client = FakeGoogleChatRestClient();

      final result = await client.send(spaceName: 'spaces/AAA', card: const {'cardsV2': []}, threadKey: 'task-1');

      expect(client.sentCards, hasLength(1));
      expect(client.sentCards.single.$1, 'spaces/AAA');
      expect(client.sentCards.single.$2, {'cardsV2': <dynamic>[]});
      expect(result.messageName, isNotNull);
      expect(result.threadName, isNotNull);
    });

    test('answers a thread-name text send and reflects the targeted thread', () async {
      final client = FakeGoogleChatRestClient();

      final result = await client.send(spaceName: 'spaces/AAA', text: 'Hello', threadName: 'spaces/AAA/threads/CCC');

      expect(client.sentMessages, [('spaces/AAA', 'Hello')]);
      expect(result.messageName, isNotNull);
      expect(result.threadName, 'spaces/AAA/threads/CCC');
    });

    test('a failing card send reports no message name', () async {
      final client = FakeGoogleChatRestClient(failCard: true);

      final result = await client.send(spaceName: 'spaces/AAA', card: const {'cardsV2': []});

      expect(result.messageName, isNull);
      expect(client.sentCards, hasLength(1));
    });

    test('the send callback overrides the recorded default answer', () async {
      final client = FakeGoogleChatRestClient(
        onSend: ({required spaceName, text, card, threadKey, threadName}) async =>
            (messageName: '$spaceName/messages/fixed', threadName: null),
      );

      final result = await client.send(spaceName: 'spaces/AAA', text: 'Hello');

      expect(result.messageName, 'spaces/AAA/messages/fixed');
      expect(client.sentMessages, [('spaces/AAA', 'Hello')]);
    });
  });
}
