import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeChannelManager, NullIoSink;
import 'package:dartclaw_whatsapp/dartclaw_whatsapp.dart';
import 'package:test/test.dart';

// ---------------------------------------------------------------------------
// Test doubles
// ---------------------------------------------------------------------------
class FakeGowaManager extends GowaManager {
  bool started = false;
  bool stopped = false;
  bool wasReset = false;
  final List<(String, String)> sentTexts = [];
  final List<(String, String)> sentMedia = [];
  final List<(String, bool)> chatPresenceCalls = [];
  final List<(String, bool)> chatPresenceUpdates = [];
  final List<String> lifecycleEvents = [];
  Completer<void>? nextPresenceGate;
  bool failNextPresence = false;
  Object? mediaError;
  GowaStatus statusResult = (isConnected: false, isLoggedIn: false, deviceId: null);
  GowaLoginQr loginQrResult = (url: null, durationSeconds: 60);

  new()
    : super(
        executable: 'whatsapp',
        processFactory: (exe, args, {workingDirectory, environment, includeParentEnvironment = true}) async {
          return _NeverExitProcess();
        },
      );

  @override
  Future<void> start() async {
    started = true;
  }

  @override
  Future<void> stop() async {
    stopped = true;
  }

  @override
  Future<void> reset() async {
    wasReset = true;
    lifecycleEvents.add('reset');
  }

  @override
  Future<void> sendText(String jid, String text, {bool Function()? canDeliver}) async {
    if (canDeliver?.call() == false) return;
    sentTexts.add((jid, text));
  }

  @override
  Future<void> sendMedia(String jid, String filePath, {String? caption}) async {
    if (mediaError case final error?) throw error;
    sentMedia.add((jid, filePath));
  }

  @override
  Future<void> sendChatPresence(String jid, {required bool isTyping}) async {
    chatPresenceCalls.add((jid, isTyping));
    final gate = nextPresenceGate;
    nextPresenceGate = null;
    final shouldFail = failNextPresence;
    failNextPresence = false;
    await gate?.future;
    if (shouldFail) throw StateError('presence failed');
    chatPresenceUpdates.add((jid, isTyping));
    lifecycleEvents.add('typing:${isTyping ? 'start' : 'stop'}:$jid');
  }

  @override
  Future<GowaStatus> status() async => statusResult;

  @override
  Future<GowaLoginQr> loginQr() async => loginQrResult;
}

class _NeverExitProcess implements Process {
  @override
  int get pid => 1;
  @override
  IOSink get stdin => NullIoSink();
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  Future<int> get exitCode => Completer<int>().future;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => true;
}

/// Build a GOWA v8 webhook envelope for testing.
Map<String, dynamic> _v8Envelope({String event = 'message', String? deviceId, required Map<String, dynamic> payload}) =>
    {'event': event, 'device_id': ?deviceId, 'payload': payload};

void main() {
  late FakeGowaManager gowa;
  late FakeChannelManager channelManager;
  late WhatsAppChannel channel;

  setUp(() {
    gowa = FakeGowaManager();
    channelManager = FakeChannelManager();
    channel = WhatsAppChannel(
      gowa: gowa,
      config: WhatsAppConfig(enabled: true, groupAccess: GroupAccessMode.open),
      dmAccess: DmAccessController(mode: DmAccessMode.open),
      mentionGating: MentionGating(requireMention: false, mentionPatterns: [], ownJid: ''),
      channelManager: channelManager,
    );
  });

  test('delayed text rechecks authority when the sidecar HTTP request is ready', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <String>[];
    server.listen((request) async {
      requests.add(await utf8.decoder.bind(request).join());
      await request.response.close();
    });
    final outbound = WhatsAppChannel(
      gowa: GowaManager(executable: 'unused', port: server.port),
      config: WhatsAppConfig(enabled: true, groupAccess: GroupAccessMode.open),
      dmAccess: DmAccessController(mode: DmAccessMode.open),
      mentionGating: MentionGating(requireMention: false, mentionPatterns: [], ownJid: ''),
    );
    var permitted = true;
    final queued = outbound.sendMessage(
      '123456@s.whatsapp.net',
      ChannelResponse(text: 'withhold this notice', canDeliver: () => permitted),
    );
    permitted = false;
    await queued;
    await outbound.sendMessage('123456@s.whatsapp.net', const ChannelResponse(text: 'allowed notice'));

    expect(requests, [contains('allowed notice')]);
  });

  group('WhatsAppChannel', () {
    test('name and type', () {
      expect(channel.name, 'whatsapp');
      expect(channel.type, ChannelType.whatsapp);
    });

    test('ownsJid matches WhatsApp JID formats', () {
      expect(channel.ownsJid('123456@s.whatsapp.net'), isTrue);
      expect(channel.ownsJid('group123@g.us'), isTrue);
      expect(channel.ownsJid('user@telegram.org'), isFalse);
      expect(channel.ownsJid('plain-string'), isFalse);
    });

    test('jidToPhone extracts the paired number without accepting a device UUID', () {
      expect(jidToPhone('12345678901:3@s.whatsapp.net'), '+12345678901');
      expect(jidToPhone('e9dcda83-98f2-43bd-a59b-caec48111492'), isNull);
      expect(jidToPhone(null), isNull);
    });

    test('connect starts GOWA', () async {
      await channel.connect();
      expect(gowa.started, isTrue);
    });

    test('disconnect resets GOWA for re-pairing', () async {
      await channel.disconnect();
      expect(gowa.wasReset, isTrue);
    });

    test('sendMessage sends text via GOWA', () async {
      await channel.sendMessage('123@s.whatsapp.net', ChannelResponse(text: 'Hello'));
      expect(gowa.sentTexts, [('123@s.whatsapp.net', 'Hello')]);
    });

    test('sendMessage sends media before text', () async {
      await channel.sendMessage(
        '123@s.whatsapp.net',
        ChannelResponse(text: 'Caption', mediaAttachments: ['/tmp/photo.jpg']),
      );
      expect(gowa.sentMedia, [('123@s.whatsapp.net', '/tmp/photo.jpg')]);
      expect(gowa.sentTexts, [('123@s.whatsapp.net', 'Caption')]);
    });

    test('sendMessage reports a file that did not send, and sends no caption for it', () async {
      gowa.mediaError = StateError('upload refused');

      expect(channel.sendsFiles, isTrue);
      await expectLater(
        channel.sendMessage(
          '123@s.whatsapp.net',
          ChannelResponse(text: 'Caption', mediaAttachments: ['/tmp/photo.jpg']),
        ),
        throwsStateError,
      );
      expect(gowa.sentTexts, isEmpty);
    });

    test('sendMessage skips empty text', () async {
      await channel.sendMessage('123@s.whatsapp.net', ChannelResponse(text: '', mediaAttachments: ['/tmp/photo.jpg']));
      expect(gowa.sentMedia, hasLength(1));
      expect(gowa.sentTexts, isEmpty);
    });

    test('startTyping and stopTyping delegate chat presence for DMs and groups', () async {
      await channel.startTyping('123@s.whatsapp.net');
      await channel.stopTyping('123@s.whatsapp.net');
      await channel.startTyping('group@g.us');
      await channel.stopTyping('group@g.us');

      expect(gowa.chatPresenceUpdates, [
        ('123@s.whatsapp.net', true),
        ('123@s.whatsapp.net', false),
        ('group@g.us', true),
        ('group@g.us', false),
      ]);
    });

    test('keeps shared recipient typing active until every turn settles', () async {
      final startGate = Completer<void>();
      gowa.nextPresenceGate = startGate;

      final starts = [
        channel.startTyping('group@g.us'),
        channel.startTyping('group@g.us'),
        channel.startTyping('group@g.us'),
      ];
      await pumpEventQueue();

      expect(gowa.chatPresenceCalls, [('group@g.us', true)]);

      startGate.complete();
      await Future.wait(starts);
      await channel.stopTyping('group@g.us');
      await channel.stopTyping('group@g.us');

      expect(gowa.chatPresenceUpdates, [('group@g.us', true)]);

      await channel.stopTyping('group@g.us');
      expect(gowa.chatPresenceUpdates, [('group@g.us', true), ('group@g.us', false)]);
    });

    test('an overlapping start retries after the first presence request fails', () async {
      final firstGate = Completer<void>();
      gowa
        ..nextPresenceGate = firstGate
        ..failNextPresence = true;

      final firstStart = channel.startTyping('group@g.us');
      await pumpEventQueue();
      final secondStart = channel.startTyping('group@g.us');

      firstGate.complete();
      await expectLater(firstStart, throwsStateError);
      await secondStart;

      expect(gowa.chatPresenceCalls, [('group@g.us', true), ('group@g.us', true)]);
      expect(gowa.chatPresenceUpdates, [('group@g.us', true)]);

      await channel.stopTyping('group@g.us');
      await channel.stopTyping('group@g.us');
      expect(gowa.chatPresenceUpdates.last, ('group@g.us', false));
    });

    test('a new start waits behind an in-flight last STOP', () async {
      await channel.startTyping('group@g.us');
      final stopGate = Completer<void>();
      gowa.nextPresenceGate = stopGate;

      final stopping = channel.stopTyping('group@g.us');
      await pumpEventQueue();
      final starting = channel.startTyping('group@g.us');
      await pumpEventQueue();

      expect(gowa.chatPresenceCalls, [('group@g.us', true), ('group@g.us', false)]);

      stopGate.complete();
      await stopping;
      await starting;

      expect(gowa.chatPresenceUpdates, [('group@g.us', true), ('group@g.us', false), ('group@g.us', true)]);
    });

    test('disconnect stops active typing before reset and rejects later starts', () async {
      await channel.startTyping('group@g.us');

      await channel.disconnect();
      await channel.startTyping('group@g.us');

      expect(gowa.chatPresenceUpdates, [('group@g.us', true), ('group@g.us', false)]);
      expect(gowa.lifecycleEvents, ['typing:start:group@g.us', 'typing:stop:group@g.us', 'reset']);
    });

    test('disconnect retries a failed final typing STOP', () async {
      await channel.startTyping('group@g.us');
      gowa.failNextPresence = true;

      await expectLater(channel.stopTyping('group@g.us'), throwsStateError);
      await channel.disconnect();

      expect(gowa.chatPresenceCalls, [('group@g.us', true), ('group@g.us', false), ('group@g.us', false)]);
      expect(gowa.lifecycleEvents, ['typing:start:group@g.us', 'typing:stop:group@g.us', 'reset']);
    });

    // ---- v8 webhook parsing ----

    // ADR-073: Webhook redelivery reuses the native source, even on a replacement process.
    test('stable ingress scopes a GOWA message ID to its sender and chat', () {
      String emit(String sender, {String? group}) {
        channel.handleWebhook(
          _v8Envelope(
            payload: {'from': sender, 'chat_id': group ?? sender, 'message_id': 'native-123', 'body': 'Same text'},
          ),
        );
        return ChannelClaims.source(channelManager.received.last);
      }

      final first = emit('123@s.whatsapp.net');
      expect(emit('123@s.whatsapp.net'), first);
      expect(emit('456@s.whatsapp.net'), isNot(first));
      expect(emit('123@s.whatsapp.net', group: 'grp@g.us'), isNot(first));
    });

    test('handleWebhook routes DM message (v8 envelope)', () {
      channel.handleWebhook(
        _v8Envelope(
          payload: {
            'from': '123@s.whatsapp.net',
            'body': 'Hello agent',
            'chat_id': '123@s.whatsapp.net',
            'from_name': 'Alice',
          },
        ),
      );
      expect(channelManager.received, hasLength(1));
      expect(channelManager.received.first.text, 'Hello agent');
      expect(channelManager.received.first.senderJid, '123@s.whatsapp.net');
      expect(channelManager.received.first.metadata['pushname'], 'Alice');
    });

    test('handleWebhook parses group message (v8 envelope)', () {
      channel.handleWebhook(
        _v8Envelope(
          payload: {'from': '123@s.whatsapp.net', 'body': 'group msg', 'chat_id': 'grp@g.us', 'from_name': 'Bob'},
        ),
      );
      expect(channelManager.received, hasLength(1));
      expect(channelManager.received.first.groupJid, 'grp@g.us');
    });

    test('handleWebhook ignores non-message events', () {
      channel.handleWebhook(
        _v8Envelope(
          event: 'reaction',
          payload: {'from': '123@s.whatsapp.net', 'body': 'some reaction', 'chat_id': '123@s.whatsapp.net'},
        ),
      );
      expect(channelManager.received, isEmpty);
    });

    test('handleWebhook ignores is_from_me messages', () {
      channel.handleWebhook(
        _v8Envelope(
          payload: {
            'from': '123@s.whatsapp.net',
            'body': 'my own message',
            'chat_id': '123@s.whatsapp.net',
            'is_from_me': true,
          },
        ),
      );
      expect(channelManager.received, isEmpty);
    });

    test('handleWebhook drops message with missing body', () {
      channel.handleWebhook(_v8Envelope(payload: {'from': '123@s.whatsapp.net', 'chat_id': '123@s.whatsapp.net'}));
      expect(channelManager.received, isEmpty);
    });

    test('handleWebhook drops message with missing from', () {
      channel.handleWebhook(_v8Envelope(payload: {'body': 'text', 'chat_id': '123@s.whatsapp.net'}));
      expect(channelManager.received, isEmpty);
    });

    test('handleWebhook handles malformed envelope gracefully', () {
      // Missing payload entirely
      channel.handleWebhook({'event': 'message'});
      expect(channelManager.received, isEmpty);

      // Payload is not a map
      channel.handleWebhook({'event': 'message', 'payload': 'invalid'});
      expect(channelManager.received, isEmpty);
    });

    test('handleWebhook preserves replied_to_id in metadata', () {
      channel.handleWebhook(
        _v8Envelope(
          payload: {
            'from': '123@s.whatsapp.net',
            'body': 'replying',
            'chat_id': '123@s.whatsapp.net',
            'replied_to_id': 'msg-id-456',
          },
        ),
      );
      expect(channelManager.received.first.metadata['repliedToId'], 'msg-id-456');
    });

    test('handleWebhook respects group disabled policy', () {
      final disabledChannel = WhatsAppChannel(
        gowa: gowa,
        config: WhatsAppConfig(enabled: true, groupAccess: GroupAccessMode.disabled),
        dmAccess: DmAccessController(mode: DmAccessMode.open),
        mentionGating: MentionGating(requireMention: false, mentionPatterns: [], ownJid: ''),
        channelManager: channelManager,
      );

      disabledChannel.handleWebhook(
        _v8Envelope(payload: {'from': '123@s.whatsapp.net', 'body': 'group msg', 'chat_id': 'grp@g.us'}),
      );
      expect(channelManager.received, isEmpty);
    });

    test('handleWebhook respects DM access control', () {
      final restrictedChannel = WhatsAppChannel(
        gowa: gowa,
        config: WhatsAppConfig(enabled: true),
        dmAccess: DmAccessController(mode: DmAccessMode.disabled),
        mentionGating: MentionGating(requireMention: false, mentionPatterns: [], ownJid: ''),
        channelManager: channelManager,
      );

      restrictedChannel.handleWebhook(
        _v8Envelope(payload: {'from': '123@s.whatsapp.net', 'body': 'Hello', 'chat_id': '123@s.whatsapp.net'}),
      );
      expect(channelManager.received, isEmpty);
    });

    test('v8 mentionedJids are empty (removed in v8)', () {
      channel.handleWebhook(
        _v8Envelope(payload: {'from': '123@s.whatsapp.net', 'body': 'Hello @bot', 'chat_id': 'grp@g.us'}),
      );
      expect(channelManager.received.first.mentionedJids, isEmpty);
    });

    test('formatResponse returns ChannelResponse list', () {
      final responses = channel.formatResponse('Hello from agent');
      expect(responses, isNotEmpty);
      expect(responses.first.text, isNotEmpty);
    });

    test('formatResponse preserves MEDIA lines as text', () {
      final response = channel.formatResponse('Report ready\nMEDIA:reports/q3.pdf').single;

      expect(response.text, contains('MEDIA:reports/q3.pdf'));
      expect(response.mediaAttachments, isEmpty);
    });

    test('formatResponse overrides Channel default with WhatsApp formatting', () {
      final responses = channel.formatResponse('Test output');
      expect(responses.first.text, '*DartClaw*\n\nTest output');
    });

    test('formatResponse converts standard Markdown to WhatsApp markup', () {
      const markdown = '''## Summary

Use **bold**, _italic_, ~~old~~, and [docs](https://example.com).

| Item | State |
| --- | --- |
| Build | **Pass** |''';

      final response = channel.formatResponse(markdown).single;

      expect(response.text, '''*DartClaw*

*Summary*

Use *bold*, _italic_, ~old~, and docs (https://example.com).

Item | State
Build | *Pass*''');
    });

    test('formatResponse balances formatting across bounded chunks', () {
      final responses = channel.formatResponse('**${'A' * 9000}**');

      expect(responses, hasLength(greaterThan(1)));
      expect(responses.every((response) => response.text.length <= 4000), isTrue);
      expect(responses.every((response) => '*'.allMatches(response.text).length.isEven), isTrue);
    });

    test('connect sets ownJid from GOWA status deviceId', () async {
      gowa.statusResult = (isConnected: true, isLoggedIn: true, deviceId: '1234567890@s.whatsapp.net');
      final mg = MentionGating(requireMention: true, mentionPatterns: [], ownJid: '');
      final ch = WhatsAppChannel(
        gowa: gowa,
        config: WhatsAppConfig(enabled: true),
        dmAccess: DmAccessController(mode: DmAccessMode.open),
        mentionGating: mg,
        channelManager: channelManager,
      );
      await ch.connect();
      expect(mg.ownJid, '1234567890@s.whatsapp.net');
    });

    test('connect handles missing deviceId gracefully', () async {
      gowa.statusResult = (isConnected: false, isLoggedIn: false, deviceId: null);
      final mg = MentionGating(requireMention: true, mentionPatterns: [], ownJid: '');
      final ch = WhatsAppChannel(
        gowa: gowa,
        config: WhatsAppConfig(enabled: true),
        dmAccess: DmAccessController(mode: DmAccessMode.open),
        mentionGating: mg,
        channelManager: channelManager,
      );
      await ch.connect();
      expect(mg.ownJid, ''); // Stays empty, no crash
    });

    // ---- DM pairing mode wiring ----

    test('pairing mode: unknown sender triggers createPairing, message NOT forwarded', () {
      final dmAccess = DmAccessController(mode: DmAccessMode.pairing);
      final pairingChannel = WhatsAppChannel(
        gowa: gowa,
        config: WhatsAppConfig(enabled: true),
        dmAccess: dmAccess,
        mentionGating: MentionGating(requireMention: false, mentionPatterns: [], ownJid: ''),
        channelManager: channelManager,
      );

      pairingChannel.handleWebhook(
        _v8Envelope(
          payload: {
            'from': 'unknown@s.whatsapp.net',
            'body': 'Hello',
            'chat_id': 'unknown@s.whatsapp.net',
            'from_name': 'Alice',
          },
        ),
      );

      // Message not forwarded
      expect(channelManager.received, isEmpty);
      // Pairing created
      expect(dmAccess.pendingPairings, hasLength(1));
      expect(dmAccess.pendingPairings.first.jid, 'unknown@s.whatsapp.net');
      expect(dmAccess.pendingPairings.first.displayName, 'Alice');
    });

    test('pairing mode: known sender (in allowlist) message forwarded normally', () {
      final dmAccess = DmAccessController(mode: DmAccessMode.pairing, allowlist: {'known@s.whatsapp.net'});
      final pairingChannel = WhatsAppChannel(
        gowa: gowa,
        config: WhatsAppConfig(enabled: true),
        dmAccess: dmAccess,
        mentionGating: MentionGating(requireMention: false, mentionPatterns: [], ownJid: ''),
        channelManager: channelManager,
      );

      pairingChannel.handleWebhook(
        _v8Envelope(payload: {'from': 'known@s.whatsapp.net', 'body': 'Hello', 'chat_id': 'known@s.whatsapp.net'}),
      );

      expect(channelManager.received, hasLength(1));
      expect(dmAccess.pendingPairings, isEmpty);
    });

    test('allowlist mode: unknown sender drops without createPairing', () {
      final dmAccess = DmAccessController(mode: DmAccessMode.allowlist);
      final allowlistChannel = WhatsAppChannel(
        gowa: gowa,
        config: WhatsAppConfig(enabled: true),
        dmAccess: dmAccess,
        mentionGating: MentionGating(requireMention: false, mentionPatterns: [], ownJid: ''),
        channelManager: channelManager,
      );

      allowlistChannel.handleWebhook(
        _v8Envelope(payload: {'from': 'unknown@s.whatsapp.net', 'body': 'Hello', 'chat_id': 'unknown@s.whatsapp.net'}),
      );

      expect(channelManager.received, isEmpty);
      expect(dmAccess.pendingPairings, isEmpty);
    });
  });

  // ---- WhatsAppConfig group_allowlist parsing ----
  group('WhatsAppConfig group_allowlist parsing', () {
    test('mixed string/map group_allowlist parses to correct entries', () {
      final warns = <String>[];
      final config = WhatsAppConfig.fromYaml({
        'group_allowlist': [
          '123@g.us',
          {'id': '456@g.us', 'name': 'Dev Team', 'model': 'sonnet'},
        ],
      }, warns);
      expect(warns, isEmpty);
      expect(config.groupIds, ['123@g.us', '456@g.us']);
      expect(config.groupAllowlist[1].name, 'Dev Team');
      expect(config.groupAllowlist[1].model, 'sonnet');
      expect(config.groupAllowlist[0].name, isNull);
    });

    test('plain string group_allowlist is backward compatible', () {
      final config = WhatsAppConfig.fromYaml({
        'group_allowlist': ['123@g.us', '456@g.us'],
      }, []);
      expect(config.groupIds, ['123@g.us', '456@g.us']);
    });

    test('allowlist access control uses groupIds', () {
      final channel = WhatsAppChannel(
        gowa: gowa,
        config: WhatsAppConfig(
          enabled: true,
          groupAccess: GroupAccessMode.allowlist,
          groupAllowlist: [const GroupEntry(id: '123@g.us')],
          requireMention: false,
        ),
        dmAccess: DmAccessController(mode: DmAccessMode.open),
        mentionGating: MentionGating(requireMention: false, mentionPatterns: [], ownJid: ''),
        channelManager: channelManager,
      );

      // Listed group -> accepted
      channel.handleWebhook(
        _v8Envelope(payload: {'from': 'sender@s.whatsapp.net', 'body': 'hi', 'chat_id': '123@g.us', 'is_group': true}),
      );
      expect(channelManager.received, hasLength(1));

      // Unlisted group -> dropped
      channel.handleWebhook(
        _v8Envelope(payload: {'from': 'sender@s.whatsapp.net', 'body': 'hi', 'chat_id': '999@g.us', 'is_group': true}),
      );
      expect(channelManager.received, hasLength(1));
    });
  });

  group('response prefix', () {
    WhatsAppChannel configured(Map<String, dynamic> yaml, {String agentName = 'Botti'}) => WhatsAppChannel(
      gowa: gowa,
      config: WhatsAppConfig.fromYaml(yaml, []),
      dmAccess: DmAccessController(mode: DmAccessMode.open),
      mentionGating: MentionGating(requireMention: false, mentionPatterns: [], ownJid: ''),
      agentName: agentName,
    );

    test('the default names the instance and claims no model', () {
      expect(configured({}).formatResponse('Hello').single.text, '*Botti*\n\nHello');
    });

    test('a configured template replaces the default on the first chunk only', () {
      final chunks = configured({'response_prefix': '[bot] _{agent.identity.name}_', 'max_chunk_size': 100})
          .formatResponse('word ' * 60);

      expect(chunks.length, greaterThan(1));
      expect(chunks.first.text, startsWith('[bot] _Botti_\n\n'));
      expect(chunks.skip(1).map((chunk) => chunk.text), everyElement(isNot(contains('[bot]'))));
      expect(chunks.map((chunk) => chunk.text.length), everyElement(lessThanOrEqualTo(100)));
    });

    test('an empty template sends the reply alone', () {
      expect(configured({'response_prefix': ''}).formatResponse('Hello').single.text, 'Hello');
    });

    test('a template naming the model is refused, because a reply does not carry its model', () {
      final warns = <String>[];
      final config = WhatsAppConfig.fromYaml({'response_prefix': '{model} -- {agent.identity.name}'}, warns);

      expect(config.responsePrefix, const WhatsAppConfig().responsePrefix);
      expect(warns, ['Invalid value for whatsapp.response_prefix: {model} is not available – using default']);
    });
  });
}
