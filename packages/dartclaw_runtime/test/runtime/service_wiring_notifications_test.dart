import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/runtime/service_wiring.dart' show sendNotificationToOriginChannel;
import 'package:dartclaw_runtime/src/task/channel_notification_delivery.dart';
import 'package:dartclaw_runtime/src/task/channel_work_authority.dart';
import 'package:dartclaw_runtime/src/task/task_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:test/test.dart';

void main() {
  late TaskService tasks;
  late FakeChannel slack;
  late FakeThreadedNotifications threads;
  late ChannelManager manager;
  late ChannelNotificationDelivery delivery;
  late Set<String> allowed;

  setUp(() {
    tasks = TaskService(InMemoryTaskRepository());
    threads = FakeThreadedNotifications();
    slack = FakeChannel(type: ChannelType.slack, ownsAllJids: true, threadedNotifications: threads);
    manager = ChannelManager(queue: RecordingMessageQueue(), config: const ChannelConfig.defaults())
      ..registerChannel(slack);
    allowed = {'C1', 'U1', 'C2', '+4670'};
    delivery = ChannelNotificationDelivery(
      authority: ChannelWorkAuthority(
        (origin) => allowed.contains(origin.recipientId) ? GroupEntry(id: origin.recipientId!) : null,
      ),
    );
  });
  tearDown(() => tasks.dispose());

  Future<void> notify({String session = 'one', TurnProvenance? caller, String? taskId}) =>
      sendNotificationToOriginChannel(
        sessionId: session,
        text: 'Loop detected',
        label: 'loop detection',
        taskService: tasks,
        channelManager: manager,
        delivery: delivery,
        provenance: caller,
        taskId: taskId,
      );

  TurnProvenance live(String recipient, String sessionKey, {required bool dm, String? rawThread}) =>
      TurnProvenance.channel(
        channelType: ChannelType.slack,
        sessionKey: sessionKey,
        recipientId: recipient,
        threadId: rawThread == null ? null : '$recipient:$rawThread',
        senderId: 'U1',
        admittingRow: AllowlistRowRef(ChannelType.slack, dm ? AllowlistKind.dm : AllowlistKind.group, recipient),
      );

  test('warnings preserve Slack DM and shared or member-scoped group threads', () async {
    await notify(
      caller: live(
        'U1',
        SessionKey.dmPerChannelContact(channelType: 'slack', peerId: 'U1', threadId: '1.1'),
        dm: true,
        rawThread: '1.1',
      ),
    );
    await notify(
      caller: live(
        'C1',
        SessionKey.groupShared(channelType: 'slack', groupId: 'C1', threadId: '2.1'),
        dm: false,
        rawThread: '2.1',
      ),
    );
    await notify(
      caller: live(
        'C2',
        SessionKey.groupPerMember(channelType: 'slack', groupId: 'C2', peerId: 'U1', threadId: '3.1'),
        dm: false,
        rawThread: '3.1',
      ),
    );
    expect(threads.sends.map((s) => (s.recipientId, s.threadId)), [
      ('U1', 'U1:1.1'),
      ('C1', 'C1:2.1'),
      ('C2', 'C2:3.1'),
    ]);
    expect(slack.sentMessages, isEmpty);
  });

  test('plain Slack origins use their recipient and a removed route receives nothing', () async {
    await notify(
      caller: live('U1', SessionKey.dmPerChannelContact(channelType: 'slack', peerId: 'U1'), dm: true),
    );
    await notify(
      caller: live('C1', SessionKey.groupShared(channelType: 'slack', groupId: 'C1'), dm: false),
    );
    allowed.remove('C1');
    await notify(
      caller: live('C1', SessionKey.groupShared(channelType: 'slack', groupId: 'C1'), dm: false),
    );
    expect(slack.sentMessages.map((m) => (m.$1, m.$2.metadata.containsKey(threadIdMetadataKey))), [
      ('U1', false),
      ('C1', false),
    ]);
  });

  test('a task warning uses its WhatsApp origin and ignores the current conversation route', () async {
    final whatsapp = FakeChannel(type: ChannelType.whatsapp, ownsAllJids: true);
    manager.registerChannel(whatsapp);
    await tasks.create(
      id: 'task-wa',
      title: 'WhatsApp task',
      description: 'From WhatsApp',
      sessionId: 'one',
      origin: const RunOrigin(
        surface: 'whatsapp',
        channelType: 'whatsapp',
        recipientId: '+4670',
        sessionKey: 'agent:main:dm:whatsapp:%2B4670',
        senderId: '+4670',
        admittingRow: AllowlistRowRef(ChannelType.whatsapp, AllowlistKind.dm, '+4670'),
      ),
    );
    await notify(
      caller: live('U1', SessionKey.dmPerChannelContact(channelType: 'slack', peerId: 'U1'), dm: true),
      taskId: 'task-wa',
    );
    expect(whatsapp.sentMessages.single.$1, '+4670');
    expect(slack.sentMessages, isEmpty);
  });

  test('an MCP task and a web turn have no authorized destination', () async {
    await tasks.create(
      id: 'task-mcp',
      title: 'MCP task',
      description: 'From MCP',
      sessionId: 'one',
      origin: const RunOrigin(surface: 'mcp'),
    );
    await notify(
      caller: live('U1', SessionKey.dmPerChannelContact(channelType: 'slack', peerId: 'U1'), dm: true),
      taskId: 'task-mcp',
    );
    await notify(session: 'two', caller: const TurnProvenance.web());
    await notify(session: 'three');
    expect(slack.sentMessages, isEmpty);
    expect(threads.sends, isEmpty);
  });
}
