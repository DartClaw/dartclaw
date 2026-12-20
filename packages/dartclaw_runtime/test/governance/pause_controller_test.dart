import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeThreadedNotifications;
import 'package:test/test.dart';

void main() {
  group('PauseController', () {
    late PauseController controller;

    setUp(() {
      controller = PauseController();
    });

    // ---- Initial state ----

    test('starts unpaused', () {
      expect(controller.isPaused, isFalse);
      expect(controller.pausedBy, isNull);
      expect(controller.pausedAt, isNull);
      expect(controller.queueDepth, 0);
    });

    // ---- pause() ----

    test('pause() sets paused state and returns true', () {
      final result = controller.pause('alice');
      expect(result, isTrue);
      expect(controller.isPaused, isTrue);
      expect(controller.pausedBy, 'alice');
      expect(controller.pausedAt, isNotNull);
    });

    test('pause() is idempotent — returns false if already paused', () {
      controller.pause('alice');
      final secondResult = controller.pause('bob');
      expect(secondResult, isFalse);
      expect(controller.pausedBy, 'alice'); // state unchanged
    });

    // ---- enqueue() ----

    test('enqueue() queues a message and returns QueueResult.queued', () {
      controller.pause('alice');
      final msg = _msg(sender: 'user1@s.whatsapp.net', text: 'hello');
      final channel = _FakeChannel();
      final result = controller.enqueue(msg, channel, 'session:1');
      expect(result, QueueResult.queued);
      expect(controller.queueDepth, 1);
    });

    test('enqueue() returns QueueResult.full when at capacity', () {
      final smallController = PauseController(maxQueueSize: 2);
      smallController.pause('alice');
      final channel = _FakeChannel();
      final msg = _msg(sender: 'user@s.whatsapp.net', text: 'hi');

      expect(smallController.enqueue(msg, channel, 'session:1'), QueueResult.queued);
      expect(smallController.enqueue(msg, channel, 'session:2'), QueueResult.queued);
      expect(smallController.enqueue(msg, channel, 'session:3'), QueueResult.full);
      expect(smallController.queueDepth, 2);
    });

    test('enqueue() enforces per-sender pause queue limit', () {
      controller.pause('alice');
      final channel = _FakeChannel();

      expect(
        controller.enqueue(_msg(sender: 'user@s.whatsapp.net', text: '1'), channel, 'session:1', maxPauseQueued: 1),
        QueueResult.queued,
      );
      expect(
        controller.enqueue(_msg(sender: 'user@s.whatsapp.net', text: '2'), channel, 'session:1', maxPauseQueued: 1),
        QueueResult.full,
      );
      expect(
        controller.enqueue(_msg(sender: 'other@s.whatsapp.net', text: '3'), channel, 'session:1', maxPauseQueued: 1),
        QueueResult.queued,
      );
    });

    test('enqueue() exempts admin senders from per-sender pause queue limit', () {
      controller.pause('alice');
      final channel = _FakeChannel();

      expect(
        controller.enqueue(
          _msg(sender: 'admin@s.whatsapp.net', text: '1'),
          channel,
          'session:1',
          maxPauseQueued: 1,
          isAdmin: (senderId) => senderId == 'admin@s.whatsapp.net',
        ),
        QueueResult.queued,
      );
      expect(
        controller.enqueue(
          _msg(sender: 'admin@s.whatsapp.net', text: '2'),
          channel,
          'session:1',
          maxPauseQueued: 1,
          isAdmin: (senderId) => senderId == 'admin@s.whatsapp.net',
        ),
        QueueResult.queued,
      );
    });

    // ---- drain() ----

    test('drain() returns null when not paused', () {
      expect(controller.drain(), isNull);
    });

    test('drain() unpauses and clears queue', () {
      controller.pause('alice');
      final channel = _FakeChannel();
      controller.enqueue(_msg(sender: 'user@s.whatsapp.net', text: 'hi'), channel, 'session:1');
      controller.drain();
      expect(controller.isPaused, isFalse);
      expect(controller.queueDepth, 0);
      expect(controller.pausedBy, isNull);
      expect(controller.pausedAt, isNull);
    });

    test('drain() returns an empty list when queue is empty', () {
      controller.pause('alice');
      final result = controller.drain();
      expect(result, isNotNull);
      expect(result!.isEmpty, isTrue);
    });

    test('drain() returns every original from the same sender in arrival order', () {
      controller.pause('alice');
      final channel = _FakeChannel();
      final first = _msg(sender: 'bob@wa', text: 'msg1');
      final second = _msg(sender: 'bob@wa', text: 'msg2');
      controller.enqueue(first, channel, 'sess:1');
      controller.enqueue(second, channel, 'sess:1');

      final result = controller.drain()!;
      expect(result.map((entry) => entry.message), [same(first), same(second)]);
      expect(result.map((entry) => entry.sessionKey), ['sess:1', 'sess:1']);
      expect(result.map((entry) => entry.channel), [same(channel), same(channel)]);
    });

    test('drain() carries every paused message\'s attachments onto the resumed turn in arrival order', () {
      controller.pause('alice');
      final channel = _FakeChannel();
      ChannelAttachment file(String name) => ChannelAttachment(filename: name, mediaType: 'text/plain', bytes: [1]);
      controller.enqueue(
        ChannelMessage(
          channelType: ChannelType.whatsapp,
          senderJid: 'bob@wa',
          text: 'first',
          attachments: [file('a.txt')],
        ),
        channel,
        'sess:1',
      );
      controller.enqueue(_msg(sender: 'bob@wa', text: 'second'), channel, 'sess:1');
      controller.enqueue(
        ChannelMessage(
          channelType: ChannelType.whatsapp,
          senderJid: 'bob@wa',
          text: 'third',
          attachments: [file('b.txt'), file('c.txt')],
        ),
        channel,
        'sess:1',
      );

      expect(controller.drain()!.map((entry) => entry.message.attachments.map((file) => file.filename)), [
        ['a.txt'],
        <String>[],
        ['b.txt', 'c.txt'],
      ]);
    });

    test('drain() retains independent senders with the same display name', () {
      controller.pause('alice');
      final channel = _FakeChannel();
      for (final (sender, text) in [('alice@wa', 'hello'), ('bob@wa', 'world')]) {
        controller.enqueue(
          ChannelMessage(
            channelType: ChannelType.whatsapp,
            senderJid: sender,
            text: text,
            groupJid: 'team',
            metadata: const {'senderDisplayName': 'Alex'},
          ),
          channel,
          'sess:1',
        );
      }
      final result = controller.drain()!;
      expect(result.map((entry) => (entry.message.senderJid, entry.message.senderDisplayName, entry.message.text)), [
        ('alice@wa', 'Alex', 'hello'),
        ('bob@wa', 'Alex', 'world'),
      ]);
    });

    test('drain() partitions messages by session key', () {
      controller.pause('alice');
      final channel = _FakeChannel();
      controller.enqueue(_msg(sender: 'alice@wa', text: 'msg-a'), channel, 'sess:1');
      controller.enqueue(_msg(sender: 'bob@wa', text: 'msg-b'), channel, 'sess:2');
      final result = controller.drain()!;
      expect(result.map((turn) => turn.sessionKey), containsAll(['sess:1', 'sess:2']));
      expect(result.singleWhere((turn) => turn.sessionKey == 'sess:1').message.senderJid, 'alice@wa');
      expect(result.singleWhere((turn) => turn.sessionKey == 'sess:2').message.senderJid, 'bob@wa');
    });

    test('drain() keeps threads separate within a shared Google Chat conversation', () {
      controller.pause('admin');
      final channel = _FakeChannel(threadedNotifications: FakeThreadedNotifications(threadMetadataKey: 'threadName'));
      for (final (thread, text) in [('one', 'alpha'), ('two', 'beta'), ('one', 'gamma')]) {
        controller.enqueue(
          ChannelMessage(
            channelType: ChannelType.googlechat,
            senderJid: 'users/alice',
            groupJid: 'spaces/team',
            text: text,
            metadata: {'threadName': 'spaces/team/threads/$thread'},
          ),
          channel,
          'shared-space',
        );
      }

      final turns = controller.drain()!;
      expect(turns.map((turn) => turn.sessionKey), ['shared-space', 'shared-space', 'shared-space']);
      expect(turns.map((turn) => (turn.message.metadata['threadName'], turn.message.text)), [
        ('spaces/team/threads/one', 'alpha'),
        ('spaces/team/threads/two', 'beta'),
        ('spaces/team/threads/one', 'gamma'),
      ]);
    });

    test('drain() keeps different DM rows separate even when they share a session key', () {
      controller.pause('admin');
      final channel = _FakeChannel();
      controller.enqueue(_msg(sender: 'alice@wa', text: 'first'), channel, 'shared');
      controller.enqueue(_msg(sender: 'bob@wa', text: 'second'), channel, 'shared');

      final result = controller.drain()!;

      expect(result, hasLength(2));
      expect(result.map((turn) => turn.message.senderJid), unorderedEquals(['alice@wa', 'bob@wa']));
    });

    test('drain() preserves chronological sender order', () {
      controller.pause('admin');
      final channel = _FakeChannel();
      controller.enqueue(_msg(sender: 'charlie@wa', text: '1st', group: 'team'), channel, 's');
      controller.enqueue(_msg(sender: 'alpha@wa', text: '2nd', group: 'team'), channel, 's');
      controller.enqueue(_msg(sender: 'charlie@wa', text: '3rd', group: 'team'), channel, 's');
      expect(controller.drain()!.map((turn) => turn.message.senderJid), ['charlie@wa', 'alpha@wa', 'charlie@wa']);
    });

    // ---- reset() ----

    test('reset() clears all state without drain', () {
      controller.pause('alice');
      final channel = _FakeChannel();
      controller.enqueue(_msg(sender: 'user@wa', text: 'hi'), channel, 'sess:1');
      controller.reset();
      expect(controller.isPaused, isFalse);
      expect(controller.queueDepth, 0);
      expect(controller.pausedBy, isNull);
    });

    // ---- queueDepth ----

    test('queueDepth increments with each enqueue', () {
      controller.pause('admin');
      final channel = _FakeChannel();
      expect(controller.queueDepth, 0);
      controller.enqueue(_msg(sender: 'a@wa', text: '1'), channel, 's');
      expect(controller.queueDepth, 1);
      controller.enqueue(_msg(sender: 'a@wa', text: '2'), channel, 's');
      expect(controller.queueDepth, 2);
    });
  });
}

ChannelMessage _msg({required String sender, required String text, String? group}) {
  return ChannelMessage(channelType: ChannelType.whatsapp, senderJid: sender, groupJid: group, text: text);
}

class _FakeChannel extends Channel {
  new({this.threadedNotifications});

  @override
  final ThreadedNotifications? threadedNotifications;

  @override
  final String name = 'fake';
  @override
  final ChannelType type = ChannelType.whatsapp;

  final List<(String, ChannelResponse)> sent = [];

  @override
  bool ownsJid(String jid) => true;

  @override
  Future<void> connect() async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> sendMessage(String recipientId, ChannelResponse response) async {
    sent.add((recipientId, response));
  }
}
