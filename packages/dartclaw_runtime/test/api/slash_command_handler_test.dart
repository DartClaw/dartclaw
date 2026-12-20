import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show InMemoryTaskRepository;
import 'package:test/test.dart';

void main() {
  late Directory tempDir;
  late EventBus eventBus;
  late TaskService tasks;
  late SessionService sessions;
  late MessageService messages;
  late ChannelManager channelManager;
  late SlashCommandHandler handler;
  late int emergencyStopCalls;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('slash_command_handler_test_');
    eventBus = EventBus();
    tasks = TaskService(InMemoryTaskRepository(), eventBus: eventBus);
    sessions = SessionService(baseDir: tempDir.path, eventBus: eventBus);
    messages = MessageService(baseDir: tempDir.path);
    channelManager = ChannelManager(queue: _NoopMessageQueue(), config: const ChannelConfig.defaults());
    emergencyStopCalls = 0;
    handler = SlashCommandHandler(
      taskService: tasks,
      sessionService: sessions,
      resetService: SessionResetService(sessions: sessions, messages: messages),
      channelManager: channelManager,
      onEmergencyStop: (stoppedBy) async {
        emergencyStopCalls++;
        return const EmergencyStopResult(turnsCancelled: 2, tasksCancelled: 1);
      },
    );
  });

  tearDown(() async {
    await channelManager.dispose();
    await tasks.dispose();
    await messages.dispose();
    await eventBus.dispose();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('/new creates a task, stores origin, and fires a slash_command event', () async {
    final events = <TaskStatusChangedEvent>[];
    final sub = eventBus.on<TaskStatusChangedEvent>().listen(events.add);
    addTearDown(sub.cancel);

    final response = await handler.handle(
      const SlashCommand(name: 'new', arguments: 'analyze competitor pricing'),
      spaceName: 'spaces/AAAA',
      senderJid: 'users/123',
      spaceType: 'DM',
      sourceMessageId: 'spaces/AAAA/messages/BBBB',
    );

    final created = (await tasks.list()).single;

    expect(created.title, 'analyze competitor pricing');
    expect(created.description, 'analyze competitor pricing');
    expect(created.status, TaskStatus.queued);
    expect(
      created.origin,
      RunOrigin(
        surface: ChannelType.googlechat.name,
        channelType: ChannelType.googlechat.name,
        recipientId: 'spaces/AAAA',
        sessionKey: channelManager.deriveSessionKey(
          ChannelMessage(
            channelType: ChannelType.googlechat,
            senderJid: 'users/123',
            text: '',
            metadata: const {'spaceName': 'spaces/AAAA'},
          ),
        ),
        senderId: 'users/123',
        requestId: 'spaces/AAAA/messages/BBBB',
      ),
    );
    expect(events, hasLength(1));
    expect(events.single.oldStatus, TaskStatus.draft);
    expect(events.single.newStatus, TaskStatus.queued);
    expect(events.single.trigger, 'slash_command');

    final card = _singleCard(response);
    final header = card['header'] as Map<String, dynamic>;
    expect(
      header['title'],
      allOf(contains('Task created: analyze competitor pricing'), contains('Queued (will start when a slot opens)')),
    );
    expect(header['subtitle'], 'queued');
  });

  test('/new refuses the retired research type with explicit-profile remediation', () async {
    final response = await handler.handle(
      const SlashCommand(name: 'new', arguments: 'research: analyze competitor pricing'),
      spaceName: 'spaces/AAAA',
      senderJid: 'users/123',
      spaceType: 'DM',
    );

    expect(await tasks.list(), isEmpty);
    final header = _singleCard(response)['header'] as Map<String, dynamic>;
    expect(header['title'], 'Task Type Retired');
    expect(header['subtitle'], 'Error');
    expect(response.toString(), allOf(contains('securityProfile'), contains('research')));
  });

  for (final (spaceName, spaceType, expected) in [
    ('spaces/ENG', 'SPACE', 'channel:googlechat:group:spaces/ENG'),
    ('spaces/DM', 'DM', 'channel:googlechat:dm:users/7'),
    ('spaces/DM', 'DIRECT_MESSAGE', 'channel:googlechat:dm:users/7'),
    ('spaces/OPEN', 'SPACE', null),
  ]) {
    test('/new in $spaceName ($spaceType) records the admitting reader', () async {
      handler = SlashCommandHandler(
        taskService: tasks,
        channelManager: channelManager,
        workGrantFor: (group, peer) {
          final row = switch ((group, peer)) {
            ('spaces/ENG', _) => AllowlistRowRef.parse('channel:googlechat:group:spaces/ENG'),
            (null, 'users/7') => AllowlistRowRef.parse('channel:googlechat:dm:users/7'),
            _ => null,
          };
          return (reference: row, bindingProof: row == null ? null : 'fixture-proof');
        },
      );
      await handler.handle(
        const SlashCommand(name: 'new', arguments: 'check the release notes'),
        spaceName: spaceName,
        senderJid: 'users/7',
        spaceType: spaceType,
      );

      final created = (await tasks.list()).single;
      final origin = created.origin;
      expect(origin.admittingRow?.id, expected);
      expect(origin.workBindingProof, expected == null ? null : 'fixture-proof');
      if (expected == null) expect(origin.toJson(), isNot(contains('admittingRow')));
    });
  }

  test('/new refuses the retired coding type with worktree-declaration remediation', () async {
    final response = await handler.handle(
      const SlashCommand(name: 'new', arguments: 'coding: fix the login page'),
      spaceName: 'spaces/AAAA',
      senderJid: 'users/123',
      spaceType: 'DM',
    );

    expect(await tasks.list(), isEmpty);
    final header = _singleCard(response)['header'] as Map<String, dynamic>;
    expect(header['title'], 'Task Type Retired');
    expect(response.toString(), allOf(contains('needsWorktree'), contains('coding')));
  });

  test('/new keeps an inert leading token in the task description', () async {
    await handler.handle(
      const SlashCommand(name: 'new', arguments: 'draft release notes'),
      spaceName: 'spaces/AAAA',
      senderJid: 'users/123',
      spaceType: 'DM',
    );
    await handler.handle(
      const SlashCommand(name: 'new', arguments: 'migration_plan: prepare cutover'),
      spaceName: 'spaces/AAAA',
      senderJid: 'users/123',
      spaceType: 'DM',
    );

    final created = await tasks.list();
    expect(created, hasLength(2));
    final defaultTask = created.firstWhere((task) => task.title == 'draft release notes');
    expect(created, contains(isA<Task>().having((task) => task.title, 'title', 'migration_plan: prepare cutover')));
    expect(defaultTask.status, TaskStatus.queued);
  });

  test('/new without a description returns an error card', () async {
    final response = await handler.handle(
      const SlashCommand(name: 'new', arguments: ''),
      spaceName: 'spaces/AAAA',
      senderJid: 'users/123',
      spaceType: 'DM',
    );

    expect(await tasks.list(), isEmpty);
    final card = _singleCard(response);
    expect(card['header'], {'title': 'Missing Description', 'subtitle': 'Error'});
    expect(_sectionText(response), contains('Usage: /new &lt;description&gt;'));
  });

  test('/reset archives the active keyed session', () async {
    final sessionKey = channelManager.deriveSessionKey(
      ChannelMessage(
        channelType: ChannelType.googlechat,
        senderJid: 'users/123',
        text: '',
        metadata: const {'spaceName': 'spaces/AAAA'},
      ),
    );
    final session = await sessions.getOrCreateByKey(sessionKey, type: SessionType.channel);

    final response = await handler.handle(
      const SlashCommand(name: 'reset', arguments: ''),
      spaceName: 'spaces/AAAA',
      senderJid: 'users/123',
      spaceType: 'DM',
    );

    expect((await sessions.getSession(session.id))!.type, SessionType.archive);
    final card = _singleCard(response);
    expect(card['header'], {'title': 'Session Reset', 'subtitle': 'Confirmation'});
    expect(_sectionText(response), contains('Session archived. Your next message will start a fresh session.'));
  });

  test('/reset returns a confirmation when no active session exists', () async {
    final response = await handler.handle(
      const SlashCommand(name: 'reset', arguments: ''),
      spaceName: 'spaces/AAAA',
      senderJid: 'users/123',
      spaceType: 'DM',
    );

    expect(_sectionText(response), contains('No active session to reset.'));
  });

  test('/status summarizes active tasks and sessions', () async {
    await tasks.create(
      id: 'task-queued',
      title: 'Investigate outage',
      description: 'Investigate outage',
      autoStart: true,
    );
    await tasks.create(id: 'task-done', title: 'Publish notes', description: 'Publish notes', autoStart: false);
    await tasks.transition('task-done', TaskStatus.cancelled);

    final activeSession = await sessions.getOrCreateByKey(
      'agent:main:group:googlechat:spaces%2FAAAA',
      type: SessionType.channel,
    );
    final archivedSession = await sessions.createSession(type: SessionType.channel);
    await sessions.updateSessionType(archivedSession.id, SessionType.archive);

    final response = await handler.handle(
      const SlashCommand(name: 'status', arguments: ''),
      spaceName: 'spaces/AAAA',
      senderJid: 'users/123',
      spaceType: 'ROOM',
    );

    final card = _singleCard(response);
    final sections = (card['sections'] as List).cast<Map<String, dynamic>>();

    expect(card['header'], {'title': 'DartClaw Status', 'subtitle': 'Current overview'});
    expect(sections[0]['header'], 'Active Tasks (1)');
    expect(sections[1]['header'], 'Sessions');
    expect(
      ((sections[0]['widgets'] as List).single as Map<String, dynamic>)['decoratedText'],
      containsPair('text', 'Investigate outage'),
    );
    expect(_sectionText(response), contains('1 active session'));
    expect(await sessions.getSession(activeSession.id), isNotNull);
  });

  test('/stop executes emergency stop for admin senders', () async {
    handler = SlashCommandHandler(
      taskService: tasks,
      sessionService: sessions,
      channelManager: channelManager,
      isAdmin: (senderId) => senderId == 'users/123',
      onEmergencyStop: (stoppedBy) async {
        emergencyStopCalls++;
        expect(stoppedBy, 'Alice');
        return const EmergencyStopResult(turnsCancelled: 2, tasksCancelled: 1);
      },
    );

    final response = await handler.handle(
      const SlashCommand(name: 'stop', arguments: ''),
      spaceName: 'spaces/AAAA',
      senderJid: 'users/123',
      senderDisplayName: 'Alice',
      spaceType: 'ROOM',
    );

    expect(emergencyStopCalls, 1);
    final card = _singleCard(response);
    expect(card['header'], {'title': 'Emergency Stop', 'subtitle': 'Confirmation'});
    expect(_sectionText(response), contains('All activity stopped by Alice.'));
  });

  test('/stop rejects non-admin senders', () async {
    handler = SlashCommandHandler(
      taskService: tasks,
      isAdmin: (_) => false,
      onEmergencyStop: (stoppedBy) async {
        emergencyStopCalls++;
        return const EmergencyStopResult(turnsCancelled: 0, tasksCancelled: 0);
      },
    );

    final response = await handler.handle(
      const SlashCommand(name: 'stop', arguments: ''),
      spaceName: 'spaces/AAAA',
      senderJid: 'users/999',
    );

    expect(emergencyStopCalls, 0);
    final card = _singleCard(response);
    expect(card['header'], {'title': 'Permission Denied', 'subtitle': 'Error'});
    expect(_sectionText(response), contains('Only admin senders can stop the agent.'));
  });

  test('unknown commands return the available command list', () async {
    final response = await handler.handle(
      const SlashCommand(name: 'foo', arguments: ''),
      spaceName: 'spaces/AAAA',
      senderJid: 'users/123',
      spaceType: 'DM',
    );

    final card = _singleCard(response);
    expect(card['header'], {'title': 'Unknown Command', 'subtitle': 'Error'});
    expect(
      _sectionText(response),
      contains('Unknown command. Available: /new, /reset, /status, /stop, /pause, /resume'),
    );
  });
}

Map<String, dynamic> _singleCard(Map<String, dynamic> response) {
  return ((response['cardsV2'] as List).single as Map<String, dynamic>)['card'] as Map<String, dynamic>;
}

String _sectionText(Map<String, dynamic> response) {
  final sections = (_singleCard(response)['sections'] as List).cast<Map<String, dynamic>>();
  return sections
      .expand((section) => (section['widgets'] as List).cast<Map<String, dynamic>>())
      .map((widget) {
        final paragraph = widget['textParagraph'];
        if (paragraph is Map<String, dynamic>) {
          return paragraph['text'] as String? ?? '';
        }
        final decorated = widget['decoratedText'];
        if (decorated is Map<String, dynamic>) {
          return decorated['text'] as String? ?? '';
        }
        return '';
      })
      .join('\n');
}

class _NoopMessageQueue extends MessageQueue {
  new()
    : super(
        dispatcher: (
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
        }) async => '',
      );

  @override
  void enqueue(ChannelMessage message, Channel channel, String sessionKey) {}
}
