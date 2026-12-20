import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_google_chat/testing.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';

import 'channel_notification_test_support.dart';

import 'package:dartclaw_slack/dartclaw_slack.dart';
import 'package:dartclaw_slack/testing.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:logging/logging.dart';
import 'package:test/test.dart';

void main() {
  late TaskService tasks;
  late EventBus eventBus;
  late Directory tempDir;
  late ThreadBindingStore store;
  late List<LogRecord> logs;
  late StreamSubscription<LogRecord> logSubscription;

  setUp(() async {
    tasks = TaskService(InMemoryTaskRepository());
    eventBus = EventBus();
    tempDir = Directory.systemTemp.createTempSync('task_notification_threads_test_');
    store = ThreadBindingStore(File('${tempDir.path}/thread-bindings.json'));
    await store.load();
    logs = [];
    Logger.root.level = Level.ALL;
    logSubscription = Logger.root.onRecord.listen(logs.add);
  });

  tearDown(() async {
    await logSubscription.cancel();
    await eventBus.dispose();
    await tasks.dispose();
    tempDir.deleteSync(recursive: true);
  });

  ChannelManager managerOf(List<Channel> channels) {
    final manager = ChannelManager(queue: RecordingMessageQueue(), config: const ChannelConfig.defaults());
    for (final channel in channels) {
      manager.registerChannel(channel);
    }
    return manager;
  }

  TaskNotificationSubscriber subscribeWith(ChannelManager manager) {
    final subscriber = TaskNotificationSubscriber(
      tasks: tasks,
      channelManager: manager,
      authority: loadedNotificationOrigin,
    );
    subscriber.subscribe(eventBus);
    addTearDown(subscriber.dispose);
    return subscriber;
  }

  Future<Task> channelTask(ChannelType type, String recipientId, {String? threadId}) {
    return tasks.create(
      id: 'task-1',
      title: 'Fix login',
      description: 'Fix the login flow',
      autoStart: true,
      origin: RunOrigin(
        surface: type.name,
        channelType: type.name,
        recipientId: recipientId,
        sessionKey: SessionKey.groupShared(channelType: type.name, groupId: recipientId),
        threadId: threadId,
        senderId: 'U1',
        admittingRow: AllowlistRowRef(type, AllowlistKind.group, recipientId),
      ),
      now: DateTime.parse('2026-03-13T10:00:00Z'),
    );
  }

  Future<void> fire(Task task, TaskStatus from, TaskStatus to) async {
    final moved = await tasks.transition(task.id, to);
    eventBus.fire(
      TaskStatusChangedEvent(
        taskId: task.id,
        oldStatus: from,
        newStatus: moved.status,
        trigger: 'system',
        timestamp: DateTime.parse('2026-03-13T10:30:00Z'),
      ),
    );
    await flushAsync();
  }

  group('through a fake capability', () {
    late FakeThreadedNotifications declared;
    late FakeChannel channel;

    setUp(() {
      declared = FakeThreadedNotifications();
      channel = FakeChannel(type: ChannelType.slack, ownsAllJids: true, threadedNotifications: declared);
    });

    test('both notifications use the admitted thread without creating a binding', () async {
      subscribeWith(managerOf([channel]));
      final task = await channelTask(ChannelType.slack, 'C1', threadId: 'C1:1.0');

      await fire(task, TaskStatus.queued, TaskStatus.running);
      await fire(task, TaskStatus.running, TaskStatus.review);

      expect(declared.sends.map((s) => (s.recipientId, s.threadKey, s.threadId)), [
        ('C1', null, 'C1:1.0'),
        ('C1', null, 'C1:1.0'),
      ]);
      expect(store.lookupByTask(task.id), isEmpty);
      expect(channel.sentMessages, isEmpty);
      expect(declared.rendered.map((n) => n.status), ['running', 'review']);
      expect(declared.rendered.last.reviewActions, isTrue);
    });

    test('an unthreaded origin receives the rendered notification in its conversation', () async {
      subscribeWith(managerOf([channel]));
      final task = await channelTask(ChannelType.slack, 'C1');

      await fire(task, TaskStatus.queued, TaskStatus.running);

      expect(declared.sends, isEmpty);
      expect(channel.sentMessages.single.$1, 'C1');
      expect(channel.sentMessages.single.$2.structuredPayload, {'fakeCard': 'Fix login'});
      expect(store.lookupByTask(task.id), isEmpty);
    });

    test('a notification after the thread was never bound goes out in no thread', () async {
      subscribeWith(managerOf([channel]));
      final task = await channelTask(ChannelType.slack, 'C1');
      await tasks.transition(task.id, TaskStatus.running);

      await fire(task, TaskStatus.running, TaskStatus.review);

      expect(declared.sends, isEmpty);
      expect(channel.sentMessages, hasLength(1));
    });

    test('a recorded thread without a transport capability is refused', () async {
      final plain = FakeChannel(type: ChannelType.slack, ownsAllJids: true);
      subscribeWith(managerOf([plain]));
      final task = await channelTask(ChannelType.slack, 'C1', threadId: 'C1:1.0');

      await fire(task, TaskStatus.queued, TaskStatus.running);

      expect(plain.sentMessages, isEmpty);
      expect(store.lookupByTask(task.id), isEmpty);
      expect(logs.where((r) => r.level == Level.WARNING && r.message.contains('task task-1')), hasLength(1));
    });

    test(
      'a failed send into the original thread is dropped with a warning and never repeated as a plain message',
      () async {
        subscribeWith(managerOf([channel]));
        final task = await channelTask(ChannelType.slack, 'C1', threadId: 'C1:1.0');
        await fire(task, TaskStatus.queued, TaskStatus.running);
        declared.existingThreadReturnsNull = true;

        await fire(task, TaskStatus.running, TaskStatus.review);

        expect(channel.sentMessages, isEmpty);
        expect(logs.where((r) => r.level == Level.WARNING && r.message.contains('task task-1')), hasLength(1));
      },
    );

    test('a throwing channel never fails the handler and leaves the task untouched', () async {
      declared.sendError = StateError('disconnected');
      subscribeWith(managerOf([channel]));
      final task = await channelTask(ChannelType.slack, 'C1', threadId: 'C1:1.0');

      await fire(task, TaskStatus.queued, TaskStatus.running);

      expect((await tasks.get(task.id))!.status, TaskStatus.running);
      expect(store.lookupByTask(task.id), isEmpty);
    });
  });

  test('a channel that declares no capability gets one plain send of the text and no thread or binding', () async {
    final whatsapp = FakeChannel(type: ChannelType.whatsapp, ownsAllJids: true);
    subscribeWith(managerOf([whatsapp]));
    final task = await channelTask(ChannelType.whatsapp, 'sender@s.whatsapp.net');

    await fire(task, TaskStatus.queued, TaskStatus.running);

    final (recipient, response) = whatsapp.sentMessages.single;
    expect(recipient, 'sender@s.whatsapp.net');
    expect(response.text, "Task 'Fix login' is now running.");
    expect(response.structuredPayload, isNull);
    expect(store.lookupByTask(task.id), isEmpty);
  });

  test('Google Chat posts both cards in the admitted native thread', () async {
    final sends = <({String? threadKey, String? threadName, bool card})>[];
    final restClient = FakeGoogleChatRestClient(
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
            fallbackOnQuoteFailure = true,
          }) async {
            sends.add((threadKey: threadKey, threadName: threadName, card: card != null));
            return (
              messageName: '$spaceName/messages/m${sends.length}',
              threadName: threadName ?? '$spaceName/threads/server-assigned',
              usedQuotedMessageMetadata: false,
            );
          },
    );
    final channel = GoogleChatChannel(config: const GoogleChatConfig(enabled: true), restClient: restClient);
    subscribeWith(managerOf([channel]));
    final task = await channelTask(ChannelType.googlechat, 'spaces/AAA', threadId: 'spaces/AAA/threads/original');

    await fire(task, TaskStatus.queued, TaskStatus.running);
    await fire(task, TaskStatus.running, TaskStatus.review);

    expect(sends, [
      (threadKey: null, threadName: 'spaces/AAA/threads/original', card: true),
      (threadKey: null, threadName: 'spaces/AAA/threads/original', card: true),
    ]);
    expect(store.lookupByTask(task.id), isEmpty);
  });

  test('a Slack task posts in the original thread and a reply is admitted without a mention', () async {
    final api = FakeSlackWebApi();
    final queue = RecordingMessageQueue();
    final manager = ChannelManager(queue: queue, config: const ChannelConfig.defaults());
    final slackChannel = SlackChannel(
      config: SlackConfig(
        enabled: true,
        dmAccess: DmAccessMode.allowlist,
        dmAllowlist: [const GroupEntry(id: 'U1')],
        groupAccess: GroupAccessMode.allowlist,
        groupAllowlist: [const GroupEntry(id: 'C1')],
      ),
      api: api,
      dmAccess: DmAccessController(mode: DmAccessMode.allowlist, allowlist: {'U1'}),
      mentionGating: MentionGating(requireMention: true, mentionPatterns: const [], ownJid: ''),
      channelManager: manager,
    );
    manager.registerChannel(slackChannel);
    subscribeWith(manager);
    const threadTs = '1700000000.000000';
    final task = await channelTask(ChannelType.slack, 'C1', threadId: 'C1:$threadTs');

    await fire(task, TaskStatus.queued, TaskStatus.running);
    await fire(task, TaskStatus.running, TaskStatus.review);

    expect(api.posts, hasLength(2));
    expect(api.posts.map((post) => (post.channel, post.threadTs)), [('C1', threadTs), ('C1', threadTs)]);
    expect(api.posts.first.blocks, isNotEmpty);
    expect(store.lookupByTask(task.id), isEmpty);

    await slackChannel.dispatch.dispatch(
      SlackEnvelope(
        kind: SlackEnvelopeKind.event,
        payload: {
          'event': {
            'type': 'message',
            'user': 'U1',
            'channel': 'C1',
            'channel_type': 'channel',
            'ts': '1700000100.000200',
            'thread_ts': threadTs,
            'text': 'looks good, accept it',
          },
        },
      ),
    );
    expect(queue.enqueued, hasLength(1), reason: 'a reply with no mention is admitted into the notified thread');
    expect(
      queue.enqueued.single.sessionKey,
      SessionKey.groupShared(channelType: 'slack', groupId: 'C1', threadId: threadTs),
    );
  });
}
