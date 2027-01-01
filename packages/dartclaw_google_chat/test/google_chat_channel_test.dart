import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show ChannelResponse, sourceMessageIdMetadataKey;
import 'package:dartclaw_google_chat/testing.dart';
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:test/test.dart';

void main() {
  late FakeGoogleChatRestClient restClient;
  late GoogleChatChannel channel;

  setUp(() {
    restClient = FakeGoogleChatRestClient();
    channel = GoogleChatChannel(config: const GoogleChatConfig(enabled: true), restClient: restClient);
  });

  group('GoogleChatChannel', () {
    test('name and type', () {
      expect(channel.name, 'googlechat');
      expect(channel.type, ChannelType.googlechat);
    });

    test('ownsJid matches Google Chat spaces', () {
      expect(channel.ownsJid('spaces/AAAA'), isTrue);
      expect(channel.ownsJid('123456@s.whatsapp.net'), isFalse);
      expect(channel.ownsJid('+1234567890'), isFalse);
      expect(channel.ownsJid(''), isFalse);
    });

    test('connect validates credentials', () async {
      await channel.connect();
      expect(restClient.testConnectionCalled, isTrue);
    });

    test('formatResponse returns single chunk for short text', () {
      final responses = channel.formatResponse('Hello');
      expect(responses, hasLength(1));
      expect(responses.first.text, 'Hello');
    });

    test('formatResponse chunks long text', () {
      final responses = channel.formatResponse('A' * 9000);
      expect(responses.length, greaterThan(1));
      expect(responses.first.text, startsWith('(1/'));
      expect(responses.last.text, startsWith('('));
      expect(responses.every((response) => response.text.length <= 4000), isTrue);
    });

    test('formatResponse balances formatting across chunks', () {
      final responses = channel.formatResponse('**${'A' * 9000}**');

      expect(responses, hasLength(greaterThan(1)));
      expect(responses.every((response) => response.text.length <= 4000), isTrue);
      expect(responses.every((response) => '*'.allMatches(response.text).length.isEven), isTrue);
    });

    test('formatResponse keeps native links intact across chunk boundaries', () {
      final label = List.filled(30, 'linked words').join(' ');
      final responses = channel.formatResponse('${'A' * 3940} [$label](https://example.com)');

      expect(responses, hasLength(greaterThan(1)));
      expect(responses.where((response) => response.text.contains('<https://example.com|$label>')), hasLength(1));
      expect(responses.every((response) => response.text.length <= 4000), isTrue);
    });

    test('formatResponse marks only the first chunk for attribution', () {
      final responses = channel.formatResponse('A' * 9000);

      expect(responses, hasLength(greaterThan(1)));
      expect(responses.first.metadata['isFirstChunk'], isTrue);
      expect(
        responses.skip(1),
        everyElement(
          predicate((ChannelResponse response) {
            return response.metadata['isFirstChunk'] == false;
          }),
        ),
      );
    });

    test('sendMessage sends text through rest client', () async {
      await channel.sendMessage('spaces/AAA', const ChannelResponse(text: 'Hello'));
      expect(restClient.sentMessages, [('spaces/AAA', 'Hello')]);
    });

    test('sendMessage skips empty text', () async {
      await channel.sendMessage('spaces/AAA', const ChannelResponse(text: ''));
      expect(restClient.sentMessages, isEmpty);
    });

    test('sendMessage replaces placeholder when available', () async {
      channel.setPlaceholder(spaceName: 'spaces/AAA', turnId: 'turn-1', messageName: 'spaces/AAA/messages/placeholder');

      await channel.sendMessage(
        'spaces/AAA',
        const ChannelResponse(text: 'Hello', metadata: {sourceMessageIdMetadataKey: 'turn-1'}),
      );

      expect(restClient.editedMessages, [('spaces/AAA/messages/placeholder', 'Hello')]);
      expect(restClient.sentMessages, isEmpty);
    });

    test('sendMessage falls back to new message when placeholder patch fails', () async {
      restClient.failEdit = true;
      channel.setPlaceholder(spaceName: 'spaces/AAA', turnId: 'turn-1', messageName: 'spaces/AAA/messages/placeholder');

      await channel.sendMessage(
        'spaces/AAA',
        const ChannelResponse(text: 'Hello', metadata: {sourceMessageIdMetadataKey: 'turn-1'}),
      );

      expect(restClient.editedMessages, [('spaces/AAA/messages/placeholder', 'Hello')]);
      expect(restClient.sentMessages, [('spaces/AAA', 'Hello')]);
    });

    test('sendMessage prepends no attribution in a DM', () async {
      channel = GoogleChatChannel(
        config: const GoogleChatConfig(enabled: true, quoteReplyMode: QuoteReplyMode.sender),
        restClient: restClient,
      );

      await channel.sendMessage(
        'spaces/AAA',
        const ChannelResponse(
          text: 'Hello',
          metadata: {
            sourceMessageIdMetadataKey: 'spaces/AAA/messages/source',
            'spaceType': 'DM',
            'senderDisplayName': 'Alice',
          },
        ),
      );

      expect(restClient.sentMessages, [('spaces/AAA', 'Hello')]);
    });

    test('sendMessage prepends attribution in GROUP_CHAT with sender mode', () async {
      channel = GoogleChatChannel(
        config: const GoogleChatConfig(enabled: true, quoteReplyMode: QuoteReplyMode.sender),
        restClient: restClient,
      );

      await channel.sendMessage(
        'spaces/AAA',
        const ChannelResponse(text: 'Hello', metadata: {'spaceType': 'GROUP_CHAT', 'senderDisplayName': 'Alice Smith'}),
      );

      expect(restClient.sentMessages, [('spaces/AAA', '*@Alice Smith* – Hello')]);
    });

    test('sendMessage prepends attribution in ROOM spaces with sender mode', () async {
      channel = GoogleChatChannel(
        config: const GoogleChatConfig(enabled: true, quoteReplyMode: QuoteReplyMode.sender),
        restClient: restClient,
      );

      await channel.sendMessage(
        'spaces/AAA',
        const ChannelResponse(text: 'Hello', metadata: {'spaceType': 'ROOM', 'senderDisplayName': 'Alice Smith'}),
      );

      expect(restClient.sentMessages, [('spaces/AAA', '*@Alice Smith* – Hello')]);
    });

    test('sendMessage applies sender attribution only to the first formatted chunk', () async {
      channel = GoogleChatChannel(
        config: const GoogleChatConfig(enabled: true, quoteReplyMode: QuoteReplyMode.sender),
        restClient: restClient,
      );

      final chunks = channel.formatResponse('A' * 9000);
      for (final chunk in chunks) {
        await channel.sendMessage(
          'spaces/AAA',
          ChannelResponse(
            text: chunk.text,
            metadata: {...chunk.metadata, 'spaceType': 'SPACE', 'senderDisplayName': 'Alice Smith'},
          ),
        );
      }

      expect(restClient.sentMessages, hasLength(chunks.length));
      expect(restClient.sentMessages.first.$2, startsWith('*@Alice Smith* – '));
      expect(restClient.sentMessages.skip(1).every((entry) => !entry.$2.startsWith('*@Alice Smith* – ')), isTrue);
    });

    test('sendMessage does not prepend attribution when senderDisplayName is missing', () async {
      channel = GoogleChatChannel(
        config: const GoogleChatConfig(enabled: true, quoteReplyMode: QuoteReplyMode.sender),
        restClient: restClient,
      );

      await channel.sendMessage('spaces/AAA', const ChannelResponse(text: 'Hello', metadata: {'spaceType': 'SPACE'}));

      expect(restClient.sentMessages, [('spaces/AAA', 'Hello')]);
    });

    test('sendMessage keeps overlapping placeholders separate within the same space', () async {
      channel.setPlaceholder(spaceName: 'spaces/AAA', turnId: 'turn-1', messageName: 'spaces/AAA/messages/first');
      channel.setPlaceholder(spaceName: 'spaces/AAA', turnId: 'turn-2', messageName: 'spaces/AAA/messages/second');

      await channel.sendMessage(
        'spaces/AAA',
        const ChannelResponse(text: 'First reply', metadata: {sourceMessageIdMetadataKey: 'turn-1'}),
      );
      await channel.sendMessage(
        'spaces/AAA',
        const ChannelResponse(text: 'Second reply', metadata: {sourceMessageIdMetadataKey: 'turn-2'}),
      );

      expect(restClient.editedMessages, [
        ('spaces/AAA/messages/first', 'First reply'),
        ('spaces/AAA/messages/second', 'Second reply'),
      ]);
      expect(restClient.sentMessages, isEmpty);
    });

    test('disconnect closes rest client', () async {
      await channel.disconnect();
      expect(restClient.closeCalled, isTrue);
    });
  });
}
