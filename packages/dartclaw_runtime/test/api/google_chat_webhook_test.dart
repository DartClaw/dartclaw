import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_google_chat/testing.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../auth/auth_test_support.dart';

Map<String, dynamic> _payload({
  String type = 'MESSAGE',
  String? text = 'Hello agent',
  String? argumentText,
  String senderType = 'HUMAN',
  String senderName = 'users/123',
  String userName = 'users/123',
  String spaceType = 'DM',
  String? senderAvatarUrl,
  String? threadName,
  List<Map<String, dynamic>> annotations = const [],
}) {
  final message = <String, dynamic>{
    'name': 'spaces/AAAA/messages/BBBB',
    'sender': {'name': senderName, 'type': senderType, 'avatarUrl': ?senderAvatarUrl},
    'text': text,
    'annotations': annotations,
  };
  if (argumentText != null) {
    message['argumentText'] = argumentText;
  }
  if (threadName != null) {
    message['thread'] = {'name': threadName};
  }

  return {
    'type': type,
    'space': {'name': 'spaces/AAAA', 'type': spaceType, 'displayName': 'Primary'},
    'message': message,
    'user': {'name': userName, 'displayName': 'Alice', 'type': 'HUMAN'},
  };
}

Future<Response> _post(GoogleChatWebhookHandler handler, {required Object body, Map<String, String>? headers}) {
  return handler.handle(
    Request(
      'POST',
      Uri.parse('http://localhost/integrations/googlechat'),
      headers: headers ?? {'authorization': 'Bearer token'},
      body: body is String ? body : jsonEncode(body),
    ),
  );
}

ChannelManager _buildChannelManager({
  required GoogleChatChannel channel,
  required Future<String> Function(ChannelMessage message) onDispatch,
}) {
  final queue = MessageQueue(
    debounceWindow: Duration.zero,
    maxConcurrentTurns: 1,
    dispatcher:
        (
          sessionKey,
          message, {
          required channelType,
          senderJid,
          senderDisplayName,
          groupJid,
          recipientId,
          threadId,
          attachments = const [],
          originals = const [],
        }) async {
          final dispatched = ChannelMessage(
            id: sessionKey,
            channelType: ChannelType.googlechat,
            senderJid: senderJid ?? '',
            text: message,
          );
          return onDispatch(dispatched);
        },
  );
  final manager = ChannelManager(queue: queue, config: const ChannelConfig.defaults());
  manager.registerChannel(channel);
  return manager;
}

void main() {
  late FakeGoogleChatRestClient restClient;
  late GoogleChatChannel channel;
  late FakeGoogleJwtVerifier jwtVerifier;
  late FakeChannelManager channelManager;
  late EventBus eventBus;
  late GoogleChatWebhookHandler handler;

  setUp(() {
    var sentMessageCounter = 0;
    restClient = FakeGoogleChatRestClient(
      onSend:
          ({
            required spaceName,
            text,
            card,
            threadKey,
            threadName,
            quotedMessageName,
            quotedMessageLastUpdateTime,
            textWithoutQuote,
            bool fallbackOnQuoteFailure = true,
          }) async {
            sentMessageCounter += 1;
            return (
              messageName: '$spaceName/messages/$sentMessageCounter',
              threadName: null,
              usedQuotedMessageMetadata: false,
            );
          },
    );
    channel = GoogleChatChannel(
      config: const GoogleChatConfig(
        webhookPath: '/integrations/googlechat',
        typingIndicatorMode: TypingIndicatorMode.disabled,
        dmAccess: DmAccessMode.open,
        groupAccess: GroupAccessMode.open,
      ),
      restClient: restClient,
    );
    jwtVerifier = FakeGoogleJwtVerifier();
    eventBus = EventBus();
    channelManager = FakeChannelManager();
    handler = GoogleChatWebhookHandler(
      channel: channel,
      jwtVerifier: jwtVerifier,
      config: const GoogleChatConfig(
        webhookPath: '/integrations/googlechat',
        typingIndicatorMode: TypingIndicatorMode.disabled,
        dmAccess: DmAccessMode.open,
        groupAccess: GroupAccessMode.open,
      ),
      eventBus: eventBus,
      trustedProxies: const ['192.168.1.100'],
      channelManager: channelManager,
    );
  });

  tearDown(() async {
    await eventBus.dispose();
  });

  group('JWT verification', () {
    test('rejects request with invalid JWT', () async {
      jwtVerifier.shouldVerify = false;
      final events = <FailedAuthEvent>[];
      final sub = eventBus.on<FailedAuthEvent>().listen(events.add);
      addTearDown(sub.cancel);

      final response = await _post(handler, body: _payload(), headers: {});

      expect(response.statusCode, 401);
      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(1));
      expect(events.single.source, 'webhook');
      expect(events.single.reason, 'invalid_google_chat_jwt');
      expect(events.single.limited, isFalse);
    });

    test('records the forwarded client for an invalid JWT received from a trusted proxy', () async {
      jwtVerifier.shouldVerify = false;
      final events = <FailedAuthEvent>[];
      final sub = eventBus.on<FailedAuthEvent>().listen(events.add);
      addTearDown(sub.cancel);

      final response = await handler.handle(
        Request(
          'POST',
          Uri.parse('http://localhost/integrations/googlechat'),
          headers: {'authorization': 'Bearer invalid', 'x-forwarded-for': '10.0.0.1, 10.0.0.2'},
          body: jsonEncode(_payload()),
          context: {'shelf.io.connection_info': FakeConnectionInfo('192.168.1.100')},
        ),
      );

      expect(response.statusCode, 401);
      await pumpEventQueue();
      expect(events.single.remoteKey, '10.0.0.1');
    });

    test('ignores forwarded identity for an invalid JWT received from an untrusted proxy', () async {
      jwtVerifier.shouldVerify = false;
      final events = <FailedAuthEvent>[];
      final sub = eventBus.on<FailedAuthEvent>().listen(events.add);
      addTearDown(sub.cancel);

      final response = await handler.handle(
        Request(
          'POST',
          Uri.parse('http://localhost/integrations/googlechat'),
          headers: {'authorization': 'Bearer invalid', 'x-forwarded-for': '10.0.0.1'},
          body: jsonEncode(_payload()),
          context: {'shelf.io.connection_info': FakeConnectionInfo('192.168.1.50')},
        ),
      );

      expect(response.statusCode, 401);
      await pumpEventQueue();
      expect(events.single.remoteKey, '192.168.1.50');
    });

    test('accepts valid JWT', () async {
      final response = await _post(handler, body: _payload());

      expect(response.statusCode, 200);
      expect(await response.readAsString(), '{}');
    });
  });

  group('MESSAGE events', () {
    test('processes valid MESSAGE event', () async {
      await _post(handler, body: _payload());

      expect(channelManager.received.lastOrNull, isNotNull);
      expect(channelManager.received.lastOrNull!.senderJid, 'users/123');
      expect(channelManager.received.lastOrNull!.metadata['spaceName'], 'spaces/AAAA');
    });

    test('a DM session routes by event thread while an ordinary DM stays flat', () async {
      const thread = {'name': 'spaces/AAAA/threads/DM1'};
      const space = {'name': 'spaces/AAAA', 'spaceType': 'DIRECT_MESSAGE'};
      final event = {..._payload(), 'space': space, 'thread': thread};
      await _post(handler, body: event);
      expect(channelManager.received.single.threadId, isNull);
      final session = {
        ...event,
        'space': {...space, 'sessionState': 'THREAD'},
      };
      await _post(handler, body: session);
      expect(channelManager.received.last.threadId, thread['name']);
      final invalid = await _post(
        handler,
        body: {
          ...session,
          'thread': {'name': 'spaces/OTHER/threads/DM1'},
        },
      );
      expect(invalid.statusCode, 400);
      expect(channelManager.received, hasLength(2));
    });

    test('captures thread and avatar metadata from webhook ingress', () async {
      await _post(
        handler,
        body: _payload(
          spaceType: 'ROOM',
          senderAvatarUrl: 'https://example.com/avatar.png',
          threadName: 'spaces/AAAA/threads/CCCC',
        ),
      );

      expect(channelManager.received.lastOrNull, isNotNull);
      expect(channelManager.received.lastOrNull!.metadata['senderAvatarUrl'], 'https://example.com/avatar.png');
      expect(channelManager.received.lastOrNull!.threadId, 'spaces/AAAA/threads/CCCC');
    });

    test('refuses missing thread when a legacy room declares threaded messages', () async {
      final payload = _payload(spaceType: 'ROOM');
      final space = Map<String, dynamic>.from(payload['space'] as Map<String, String>);
      space['threaded'] = true;
      payload['space'] = space;

      final refusal = await _post(handler, body: payload);

      expect(refusal.statusCode, 400);
      expect(await refusal.readAsString(), contains('thread'));
      expect(channelManager.received, isEmpty);
      expect(restClient.sentMessages, isEmpty);
    });

    test('captures space display name from webhook ingress', () async {
      await _post(handler, body: _payload(spaceType: 'ROOM'));

      expect(channelManager.received.lastOrNull, isNotNull);
      expect(channelManager.received.lastOrNull!.metadata['spaceDisplayName'], 'Primary');
    });

    test('prefers argumentText over raw text when present', () async {
      await _post(
        handler,
        body: _payload(text: '<users/app> accept', argumentText: 'accept'),
      );

      expect(channelManager.received.lastOrNull, isNotNull);
      expect(channelManager.received.lastOrNull!.text, 'accept');
    });

    test('extracts group JID for ROOM spaces', () async {
      await _post(handler, body: _payload(spaceType: 'ROOM'));

      expect(channelManager.received.lastOrNull!.groupJid, 'spaces/AAAA');
    });

    test('keeps DM messages without group JID', () async {
      await _post(handler, body: _payload(spaceType: 'DM'));

      expect(channelManager.received.lastOrNull!.groupJid, isNull);
    });

    test('extracts mentions from annotations', () async {
      await _post(
        handler,
        body: _payload(
          annotations: [
            {
              'type': 'USER_MENTION',
              'userMention': {
                'user': {'name': 'users/999'},
              },
            },
          ],
        ),
      );

      expect(channelManager.received.lastOrNull!.mentionedJids, ['users/999']);
    });

    test('filters bot messages by sender.type', () async {
      await _post(handler, body: _payload(senderType: 'BOT'));

      expect(channelManager.received.lastOrNull, isNull);
    });

    test('filters bot messages by configured bot user fallback', () async {
      handler = GoogleChatWebhookHandler(
        channel: channel,
        jwtVerifier: jwtVerifier,
        config: const GoogleChatConfig(botUser: 'users/bot', typingIndicatorMode: TypingIndicatorMode.disabled),
        channelManager: channelManager,
      );

      await _post(handler, body: _payload(senderName: 'users/bot'));

      expect(channelManager.received.lastOrNull, isNull);
    });

    test('drops empty text messages', () async {
      await _post(handler, body: _payload(text: '   '));

      expect(channelManager.received.lastOrNull, isNull);
    });

    for (final spaceType in ['DM', 'GROUP_CHAT']) {
      test('routes an unthreaded Google Chat $spaceType through ChannelManager', () async {
        ChannelMessage? queuedMessage;
        final disabledChannel = GoogleChatChannel(
          config: const GoogleChatConfig(
            webhookPath: '/integrations/googlechat',
            typingIndicatorMode: TypingIndicatorMode.disabled,
            dmAccess: DmAccessMode.open,
            groupAccess: GroupAccessMode.open,
          ),
          restClient: restClient,
        );
        final manager = _buildChannelManager(
          channel: disabledChannel,
          onDispatch: (message) async {
            queuedMessage = message;
            return 'Queued reply';
          },
        );
        handler = GoogleChatWebhookHandler(
          channel: disabledChannel,
          jwtVerifier: jwtVerifier,
          config: disabledChannel.config,
          channelManager: manager,
        );

        final payload = _payload(spaceType: spaceType);
        (payload['space'] as Map<String, Object?>)['spaceThreadingState'] = 'UNTHREADED_MESSAGES';
        final response = await _post(handler, body: payload);
        await Future<void>.delayed(const Duration(milliseconds: 10));

        expect(response.statusCode, 200);
        expect(await response.readAsString(), '{}');
        expect(queuedMessage, isNotNull);
        expect(queuedMessage!.senderJid, 'users/123');
        final key = SessionKey.parse(queuedMessage!.id);
        expect(key.scope, spaceType == 'DM' ? 'dm' : 'group');
        expect(key.channelRoute?.threadId, isNull);
        expect(restClient.sentMessages, [('spaces/AAAA', 'Queued reply')]);
      });
    }
  });

  group('ADDED_TO_SPACE', () {
    test('sends welcome message', () async {
      final response = await _post(handler, body: _payload(type: 'ADDED_TO_SPACE'));

      expect(response.statusCode, 200);
      expect(restClient.sentMessages, [('spaces/AAAA', 'Hello! I am DartClaw. Send me a message to get started.')]);
    });
  });

  group('unknown events', () {
    test('drops other event types silently', () async {
      final response = await _post(handler, body: _payload(type: 'REMOVED_FROM_SPACE'));

      expect(response.statusCode, 200);
      expect(channelManager.received.lastOrNull, isNull);
      expect(restClient.sentMessages, isEmpty);
    });
  });

  group('typing indicator', () {
    test('sends placeholder then patches it with the queued reply when enabled', () async {
      final completer = Completer<String>();
      final messageChannel = GoogleChatChannel(
        config: const GoogleChatConfig(
          typingIndicatorMode: TypingIndicatorMode.message,
          dmAccess: DmAccessMode.open,
          groupAccess: GroupAccessMode.open,
        ),
        restClient: restClient,
      );
      handler = GoogleChatWebhookHandler(
        channel: messageChannel,
        jwtVerifier: jwtVerifier,
        config: const GoogleChatConfig(
          typingIndicatorMode: TypingIndicatorMode.message,
          dmAccess: DmAccessMode.open,
          groupAccess: GroupAccessMode.open,
        ),
        channelManager: _buildChannelManager(channel: messageChannel, onDispatch: (message) => completer.future),
      );

      final response = await _post(handler, body: _payload());

      expect(response.statusCode, 200);
      expect(await response.readAsString(), '{}');
      await pumpEventQueue();
      expect(restClient.sentMessages, [('spaces/AAAA', '_DartClaw is typing..._')]);

      completer.complete('Final answer');
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(restClient.editedMessages, [('spaces/AAAA/messages/1', 'Final answer')]);
    });

    test('does not send placeholder when disabled', () async {
      final disabledChannel = GoogleChatChannel(
        config: const GoogleChatConfig(
          typingIndicatorMode: TypingIndicatorMode.disabled,
          dmAccess: DmAccessMode.open,
          groupAccess: GroupAccessMode.open,
        ),
        restClient: restClient,
      );
      handler = GoogleChatWebhookHandler(
        channel: disabledChannel,
        jwtVerifier: jwtVerifier,
        config: const GoogleChatConfig(typingIndicatorMode: TypingIndicatorMode.disabled),
        channelManager: _buildChannelManager(channel: disabledChannel, onDispatch: (message) async => 'Final answer'),
      );

      await _post(handler, body: _payload());
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(restClient.sentMessages, [('spaces/AAAA', 'Final answer')]);
      expect(restClient.editedMessages, isEmpty);
    });

    test('uses metadata messageName for emoji typing when present', () async {
      final completer = Completer<String>();
      final emojiChannel = GoogleChatChannel(
        config: const GoogleChatConfig(
          typingIndicatorMode: TypingIndicatorMode.emoji,
          dmAccess: DmAccessMode.open,
          groupAccess: GroupAccessMode.open,
        ),
        restClient: restClient,
      );
      handler = GoogleChatWebhookHandler(
        channel: emojiChannel,
        jwtVerifier: jwtVerifier,
        config: const GoogleChatConfig(typingIndicatorMode: TypingIndicatorMode.emoji),
        channelManager: _buildChannelManager(
          channel: emojiChannel,
          onDispatch: (message) async {
            return completer.future;
          },
        ),
      );

      final response = await _post(
        handler,
        body: _payload(text: 'Hello agent', senderName: 'users/123', userName: 'users/123'),
      );

      expect(response.statusCode, 200);
      expect(await response.readAsString(), '{}');
      await pumpEventQueue();
      expect(restClient.addedReactions, [('spaces/AAAA/messages/BBBB', '\u{1F440}')]);
    });
  });

  group('Workspace Add-on format', () {
    test('normalizes messagePayload into legacy MESSAGE event', () async {
      final addOnPayload = {
        'commonEventObject': {'hostApp': 'CHAT', 'platform': 'WEB'},
        'authorizationEventObject': {'systemIdToken': 'token'},
        'chat': {
          'user': {'name': 'users/123', 'displayName': 'Alice', 'type': 'HUMAN'},
          'eventTime': '2026-03-24T12:00:00Z',
          'messagePayload': {
            'space': {'name': 'spaces/AAAA', 'type': 'DM'},
            'message': {
              'name': 'spaces/AAAA/messages/BBBB',
              'sender': {'name': 'users/123', 'type': 'HUMAN'},
              'text': 'Hello from add-on',
              'annotations': <dynamic>[],
            },
          },
        },
      };

      await _post(handler, body: addOnPayload);

      expect(channelManager.received.lastOrNull, isNotNull);
      expect(channelManager.received.lastOrNull!.text, 'Hello from add-on');
      expect(channelManager.received.lastOrNull!.senderJid, 'users/123');
      expect(channelManager.received.lastOrNull!.metadata['spaceName'], 'spaces/AAAA');
    });

    test('normalizes addedToSpacePayload into legacy ADDED_TO_SPACE event', () async {
      final addOnPayload = {
        'commonEventObject': {'hostApp': 'CHAT'},
        'authorizationEventObject': {},
        'chat': {
          'user': {'name': 'users/123', 'displayName': 'Alice'},
          'addedToSpacePayload': {
            'space': {'name': 'spaces/AAAA', 'type': 'ROOM'},
          },
        },
      };

      final response = await _post(handler, body: addOnPayload);

      expect(response.statusCode, 200);
      expect(restClient.sentMessages, [('spaces/AAAA', 'Hello! I am DartClaw. Send me a message to get started.')]);
    });

    test('ignores add-on payload with unrecognized chat event key', () async {
      final addOnPayload = {
        'commonEventObject': {'hostApp': 'CHAT'},
        'authorizationEventObject': {},
        'chat': {
          'user': {'name': 'users/123'},
          'widgetUpdatedPayload': {
            'space': {'name': 'spaces/AAAA'},
          },
        },
      };

      final response = await _post(handler, body: addOnPayload);

      expect(response.statusCode, 200);
      expect(channelManager.received.lastOrNull, isNull);
    });
  });

  group('payload edge cases', () {
    test('returns 413 for oversized payloads', () async {
      final response = await handler.handle(
        Request(
          'POST',
          Uri.parse('http://localhost/integrations/googlechat'),
          headers: {'authorization': 'Bearer token', 'content-length': '${(1024 * 1024) + 1}'},
          body: '',
        ),
      );

      expect(response.statusCode, 413);
    });

    test('returns 413 for an oversized streamed payload without Content-Length', () async {
      final response = await handler.handle(
        Request(
          'POST',
          Uri.parse('http://localhost/integrations/googlechat'),
          headers: const {'authorization': 'Bearer token'},
          body: Stream<List<int>>.fromIterable([
            List<int>.filled(512 * 1024, 0x61),
            List<int>.filled(512 * 1024, 0x61),
            const [0x61],
          ]),
        ),
      );

      expect(response.statusCode, 413);
    });

    test('handles malformed JSON gracefully', () async {
      final response = await _post(handler, body: '{not-json');

      expect(response.statusCode, 200);
      expect(await response.readAsString(), '{}');
    });
  });
}
