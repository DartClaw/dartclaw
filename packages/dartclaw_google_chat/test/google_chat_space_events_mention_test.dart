import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_google_chat/testing.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeChannelManager, FakeGoogleJwtVerifier;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

const _space = 'spaces/TEAM';
const _thread = '$_space/threads/ONE';
const _otherThread = '$_space/threads/TWO';
const _bot = 'users/bot';

/// Both ingress paths over one channel and one deduplicator, as the runtime composes them.
class _Ingress {
  new(String dataDir, {bool requireMention = true, String? botUser = _bot, GoogleChatThreadLookup? tookPartInThread}) {
    final gating = MentionGating(requireMention: requireMention, mentionPatterns: const [], ownJid: botUser ?? '');
    channel = GoogleChatChannel(
      config: GoogleChatConfig(
        groupAccess: GroupAccessMode.allowlist,
        groupAllowlist: const [GroupEntry(id: _space)],
        typingIndicatorMode: TypingIndicatorMode.disabled,
        requireMention: requireMention,
        botUser: botUser,
      ),
      restClient: rest,
      mentionGating: gating,
      tookPartInThread: tookPartInThread,
    );
    final deduplicator = MessageDeduplicator();
    _webhook = GoogleChatWebhookHandler(
      channel: channel,
      jwtVerifier: FakeGoogleJwtVerifier(),
      config: channel.config,
      channelManager: manager,
      mentionGating: gating,
      deduplicator: deduplicator,
      slashCommandParser: const SlashCommandParser(),
      slashCommandHandler: _SilentSlashCommands(),
    );
    final transport = MockClient((_) async => throw StateError('Unexpected request'));
    _events = GoogleChatSpaceEventsWiring(
      pubSubClient: PubSubClient(
        authClient: transport,
        projectId: 'test',
        subscription: 'test',
        onMessage: (_) async => true,
      ),
      subscriptionManager: WorkspaceEventsManager(
        authClient: transport,
        config: const SpaceEventsConfig(enabled: true),
        dataDir: dataDir,
      ),
      adapter: CloudEventAdapter(botUser: botUser),
      deduplicator: deduplicator,
      channelManager: manager,
      channel: channel,
    );
  }

  final rest = FakeGoogleChatRestClient();
  final manager = FakeChannelManager();
  late final GoogleChatChannel channel;
  late final GoogleChatWebhookHandler _webhook;
  late final GoogleChatSpaceEventsWiring _events;

  List<String> get admitted => [for (final message in manager.received) message.text];

  /// Delivers through Pub/Sub; the result is whether the event was acked.
  Future<bool> event(String text, {String? thread = _thread, String? mentions, String space = _space}) =>
      _events.processMessage(
        ReceivedMessage(
          ackId: text,
          messageId: text,
          publishTime: '2026-12-15T13:00:00Z',
          data: base64Encode(utf8.encode(jsonEncode({'message': _message(text, thread, mentions, space)}))),
          attributes: const {'ce-type': 'google.workspace.chat.message.v1.created'},
        ),
      );

  Future<Response> webhook(String text, {String? mentions, Map<String, Object>? slashCommand}) => _webhook.handle(
    Request(
      'POST',
      Uri.parse('http://localhost/integrations/googlechat'),
      headers: const {'authorization': 'Bearer token'},
      body: jsonEncode({
        'type': 'MESSAGE',
        'space': _spaceResource(_space),
        'user': {'name': 'users/1', 'displayName': 'Alex'},
        'message': {..._message(text, _thread, mentions, _space), 'slashCommand': ?slashCommand},
      }),
    ),
  );

  static Map<String, Object> _spaceResource(String space) => {
    'name': space,
    'spaceType': 'SPACE',
    'spaceThreadingState': 'THREADED_MESSAGES',
  };

  static Map<String, Object> _message(String text, String? thread, String? mentions, String space) => {
    'name': '$space/messages/${text.replaceAll(' ', '-')}',
    'space': _spaceResource(space),
    'sender': {'name': 'users/1', 'type': 'HUMAN', 'displayName': 'Alex'},
    'text': text,
    if (thread != null) 'thread': {'name': thread},
    if (mentions != null)
      'annotations': [
        {
          'type': 'USER_MENTION',
          'userMention': {
            'user': {'name': mentions},
          },
        },
      ],
  };
}

class _SilentSlashCommands implements SlashCommandExecutor {
  @override
  Future<Map<String, dynamic>> handle(
    SlashCommand command, {
    required String spaceName,
    required String senderJid,
    String? senderDisplayName,
    String? spaceType,
    String? sourceMessageId,
    String? threadId,
  }) async => const {};
}

void main() {
  late Directory dataDir;

  setUp(() => dataDir = Directory.systemTemp.createTempSync('space_events_mention_test_'));
  tearDown(() => dataDir.deleteSync(recursive: true));

  test('a mention opens its thread and later replies there need none', () async {
    final ingress = _Ingress(dataDir.path);

    expect(await ingress.event('too early'), isTrue);
    await ingress.event('hello bot', mentions: _bot);
    await ingress.event('and also');

    expect(ingress.admitted, ['hello bot', 'and also']);
  });

  test('other unmentioned messages are acked and dropped without a reply', () async {
    final ingress = _Ingress(dataDir.path);
    await ingress.event('hello bot', mentions: _bot);

    expect(await ingress.event('elsewhere', thread: _otherThread), isTrue);
    expect(await ingress.event('to a colleague', thread: _otherThread, mentions: 'users/2'), isTrue);

    expect(ingress.admitted, ['hello bot']);
    expect(ingress.rest.sentMessages, isEmpty);
    expect(ingress.rest.getMemberDisplayNameCalls, isEmpty);
  });

  test('with require_mention off every message in an admitted space is answered, and no other space', () async {
    final ingress = _Ingress(dataDir.path, requireMention: false);

    await ingress.event('one');
    await ingress.event('two', thread: _otherThread);
    await ingress.event('refused', space: 'spaces/OTHER', thread: 'spaces/OTHER/threads/ONE');

    expect(ingress.admitted, ['one', 'two']);
  });

  test('a mention does not open a space the allowlist refuses', () async {
    final ingress = _Ingress(dataDir.path, tookPartInThread: (_, _) async => true);

    await ingress.event('hello bot', space: 'spaces/OTHER', thread: 'spaces/OTHER/threads/ONE', mentions: _bot);
    await ingress.event('reply', space: 'spaces/OTHER', thread: 'spaces/OTHER/threads/ONE');

    expect(ingress.admitted, isEmpty);
  });

  test('a mention delivered on both paths is processed once, whichever comes first', () async {
    for (final webhookFirst in [true, false]) {
      final ingress = _Ingress(dataDir.path);
      final paths = [
        () => ingress.webhook('hello bot', mentions: _bot),
        () => ingress.event('hello bot', mentions: _bot),
      ];
      for (final deliver in webhookFirst ? paths : paths.reversed) {
        await deliver();
      }
      expect(ingress.admitted, ['hello bot'], reason: 'webhook first: $webhookFirst');
    }
  });

  test(
    'without bot_user the webhook copy of a mention survives the refused Pub/Sub copy and opens the thread',
    () async {
      final ingress = _Ingress(dataDir.path, botUser: null);

      expect(await ingress.event('hello bot', mentions: _bot), isTrue);
      expect(ingress.admitted, isEmpty, reason: 'Pub/Sub cannot tell whom the mention names');
      await ingress.webhook('hello bot', mentions: _bot);
      await ingress.event('and also');
      await ingress.event('elsewhere', thread: _otherThread);

      expect(ingress.admitted, ['hello bot', 'and also']);
    },
  );

  test('a slash command run in a thread lets later replies there through', () async {
    final ingress = _Ingress(dataDir.path);

    await ingress.webhook('/status', slashCommand: {'commandId': 3});
    await ingress.event('what about the second one');

    expect(ingress.admitted, ['what about the second one']);
  });

  group('threads the bot posted in', () {
    test('a notification thread takes replies', () async {
      final ingress = _Ingress(dataDir.path);
      final post = await ingress.channel.threadedNotifications!.sendToNewThread(
        _space,
        const ChannelResponse(text: 'Run finished'),
        threadKey: 'run-1',
      );

      await ingress.event('why did it take so long', thread: post!.threadId);

      expect(ingress.admitted, ['why did it take so long']);
    });

    test('an announcement that opens a thread takes replies', () async {
      final ingress = _Ingress(dataDir.path);
      final rest = FakeGoogleChatRestClient(
        onSend: ({required spaceName, text, card, threadKey, threadName}) async =>
            (messageName: '$_space/messages/M', threadName: _otherThread),
      );
      final channel = GoogleChatChannel(
        config: ingress.channel.config,
        restClient: rest,
        mentionGating: ingress.channel.mentionGating,
      );

      await channel.sendMessage(_space, const ChannelResponse(text: 'Good morning'));

      final decision = await channel.threads.evaluate(
        ChannelMessage(
          channelType: ChannelType.googlechat,
          senderJid: 'users/1',
          groupJid: _space,
          text: 'morning',
          metadata: const {threadIdMetadataKey: _otherThread},
        ),
        dmAccess: null,
        mentionGating: channel.mentionGating,
        groupAccess: GroupAccessMode.open,
        groupAllowlist: const [],
      );
      expect(decision, ChannelInboundDecision.admitted);
    });
  });

  test('after a restart the persisted answer admits replies in a joined thread only', () async {
    final asked = <(String, String)>[];
    final ingress = _Ingress(
      dataDir.path,
      tookPartInThread: (space, thread) async {
        asked.add((space, thread));
        return thread == _thread;
      },
    );

    await ingress.event('still there');
    await ingress.event('and again');
    await ingress.event('elsewhere', thread: _otherThread);
    await ingress.event('elsewhere again', thread: _otherThread);

    expect(ingress.admitted, ['still there', 'and again']);
    expect(asked, [(_space, _thread), (_space, _otherThread)]);
  });

  test('a failed lookup nacks, and the redelivery is admitted', () async {
    var fail = true;
    final ingress = _Ingress(
      dataDir.path,
      tookPartInThread: (_, _) async => fail ? throw StateError('database is away') : true,
    );

    expect(await ingress.event('still there'), isFalse);
    fail = false;
    expect(await ingress.event('still there'), isTrue);

    expect(ingress.admitted, ['still there']);
  });
}
