import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/runtime/reserved_command_handler.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnManager;
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:test/test.dart';

import '../task/channel_notification_test_support.dart';

void main() {
  late FakeChannel channel;
  late TestEventBus eventBus;
  late InMemoryTaskRepository taskRepo;
  late TaskService taskService;
  late PauseController pauseController;

  setUp(() {
    channel = FakeChannel(
      ownedJids: {'admin@s.whatsapp.net', 'user@s.whatsapp.net'},
      threadedNotifications: FakeThreadedNotifications(threadMetadataKey: 'threadName'),
    );
    eventBus = TestEventBus();
    taskRepo = InMemoryTaskRepository();
    taskService = TaskService(taskRepo, eventBus: eventBus);
    pauseController = PauseController();
  });

  tearDown(() async {
    await eventBus.dispose();
    await taskService.dispose();
  });

  /// Governance with empty adminSenders (all senders are admins).
  const allAdminsGovernance = GovernanceConfig.defaults();

  ChannelMessage makeMessage({String text = 'hello', String senderJid = 'admin@s.whatsapp.net'}) {
    return ChannelMessage(channelType: ChannelType.whatsapp, senderJid: senderJid, text: text);
  }

  Future<String?> handle(
    ChannelMessage message, {
    GovernanceConfig? governance,
    ThreadBindingStore? threadBindingStore,
  }) {
    return ReservedCommandHandler.handle(
      message,
      channel,
      governance: governance ?? allAdminsGovernance,
      turnManagerGetter: () => FakeTurnManager(),
      taskService: taskService,
      eventBus: eventBus,
      sseBroadcast: SseBroadcast(),
      pauseController: pauseController,
      replayPausedTurns: (_) async {},
      threadBindingStore: threadBindingStore,
      workAuthority: loadedNotificationOrigin,
      callerOrigin: () => testWorkOrigin(
        message.channelType,
        resolveRecipientId(message),
        threadId: channel.threadedNotifications?.extractThread(message.metadata),
        sender: message.senderJid,
      ),
    );
  }

  Future<ThreadBindingStore> createBindingStore() async {
    final tempDir = await Directory.systemTemp.createTemp('reserved-bind-test-');
    addTearDown(() => tempDir.delete(recursive: true));
    final store = ThreadBindingStore(File('${tempDir.path}/bindings.json'));
    await store.load();
    return store;
  }

  group('ReservedCommandHandler', () {
    test('returns null for non-reserved commands', () async {
      expect(await handle(makeMessage(text: 'hello')), isNull);
      expect(await handle(makeMessage(text: 'Do something')), isNull);
      expect(await handle(makeMessage(text: '/help')), isNull);
      expect(channel.sentMessages, isEmpty);
    });

    group('rejects non-admin senders', () {
      final governance = GovernanceConfig(adminSenders: ['admin@s.whatsapp.net']);

      for (final command in ['/stop', '/pause', '/resume', '/bind task-1', '/unbind']) {
        test('$command rejected for non-admin', () async {
          final result = await handle(
            makeMessage(text: command, senderJid: 'user@s.whatsapp.net'),
            governance: governance,
          );
          expect(result, 'rejected');
          expect(channel.sentMessages, hasLength(1));
          expect(channel.sentMessages.first.$2.text, contains('Only admin senders'));
        });

        tearDown(() => channel.sentMessages.clear());
      }
    });

    test('a command-prefixed word is not a reserved command', () async {
      final governance = GovernanceConfig(adminSenders: ['admin@s.whatsapp.net']);

      for (final text in ['/pausenow', '/resumes', '/stopwatch', '/unbindings']) {
        expect(
          await handle(
            makeMessage(text: text, senderJid: 'user@s.whatsapp.net'),
            governance: governance,
          ),
          isNull,
          reason: text,
        );
      }
      // No admin rejection was sent, so a non-admin cannot make the bot speak
      // ahead of per-sender rate limiting.
      expect(channel.sentMessages, isEmpty);
      expect(pauseController.isPaused, isFalse);
    });

    test('/stop calls EmergencyStopHandler and returns executed', () async {
      final result = await handle(makeMessage(text: '/stop'));

      expect(result, 'executed');
      // No active turns or tasks — should report no activity.
      expect(channel.sentMessages, hasLength(1));
      expect(channel.sentMessages.first.$2.text, contains('No active tasks or turns to stop'));
    });

    test('/pause pauses the controller and returns executed', () async {
      final result = await handle(makeMessage(text: '/pause'));

      expect(result, 'executed');
      expect(pauseController.isPaused, isTrue);
      expect(channel.sentMessages, hasLength(1));
      expect(channel.sentMessages.first.$2.text, contains('Agent paused'));
    });

    test('/resume when not paused returns executed with appropriate message', () async {
      final result = await handle(makeMessage(text: '/resume'));

      expect(result, 'executed');
      expect(channel.sentMessages, hasLength(1));
      expect(channel.sentMessages.first.$2.text, contains('not paused'));
    });

    test('/bind without thread binding store returns rejected', () async {
      final result = await handle(makeMessage(text: '/bind task-1'), threadBindingStore: null);

      expect(result, 'rejected');
      expect(channel.sentMessages, hasLength(1));
      expect(channel.sentMessages.first.$2.text, contains('not enabled'));
    });

    test('/bind accepts a full task ID and refuses its prefix without a candidate list', () async {
      final fullId = '12345678-aaaa-bbbb-cccc-123456789abc';
      await taskService.create(
        id: fullId,
        title: 'Fix login',
        description: 'Fix login',
        configJson: const {'needsWorktree': false},
        autoStart: true,
        origin: testWorkOrigin(ChannelType.googlechat, 'admin@s.whatsapp.net', threadId: 'thread-full'),
      );
      final store = await createBindingStore();

      final fullResult = await handle(
        ChannelMessage(
          channelType: ChannelType.googlechat,
          senderJid: 'admin@s.whatsapp.net',
          text: '/bind $fullId',
          metadata: const {'threadName': 'thread-full'},
        ),
        threadBindingStore: store,
      );

      expect(fullResult, 'executed');
      expect(store.lookupByThread('googlechat', 'thread-full')?.targetId, fullId);
      expect(channel.sentMessages.single.$2.text, contains('Bound to task $fullId.'));

      channel.sentMessages.clear();
      final prefix = fullId.substring(0, 8);
      final prefixResult = await handle(
        ChannelMessage(
          channelType: ChannelType.googlechat,
          senderJid: 'admin@s.whatsapp.net',
          text: '/bind $prefix',
          metadata: const {'threadName': 'thread-prefix'},
        ),
        threadBindingStore: store,
      );

      expect(prefixResult, 'rejected');
      expect(store.lookupByThread('googlechat', 'thread-prefix'), isNull);
      expect(channel.sentMessages.single.$2.text, 'Task $prefix not found.');
      expect(channel.sentMessages.single.$2.text, isNot(contains('Matches')));
    });

    test('/bind refuses a terminal task with its full ID and creates no binding', () async {
      const terminalId = 'terminal-task-full-id';
      await taskService.create(
        id: terminalId,
        title: terminalId,
        description: terminalId,
        configJson: const {'needsWorktree': false},
        autoStart: true,
        origin: testWorkOrigin(ChannelType.googlechat, 'admin@s.whatsapp.net', threadId: 'thread-terminal'),
      );
      await taskService.transition(terminalId, TaskStatus.cancelled);
      final store = await createBindingStore();

      final terminalResult = await handle(
        ChannelMessage(
          channelType: ChannelType.googlechat,
          senderJid: 'admin@s.whatsapp.net',
          text: '/bind $terminalId',
          metadata: const {'threadName': 'thread-terminal'},
        ),
        threadBindingStore: store,
      );

      expect(terminalResult, 'rejected');
      expect(store.lookupByThread('googlechat', 'thread-terminal'), isNull);
      expect(channel.sentMessages.single.$2.text, 'Task $terminalId is cancelled — cannot bind to a completed task.');
    });

    test('concurrent /bind commands allow only one task to claim a free thread', () async {
      final store = await createBindingStore();
      const ids = ['a', 'b'];
      for (final id in ids) {
        await taskService.create(
          id: id,
          title: id,
          description: id,
          origin: testWorkOrigin(ChannelType.googlechat, 'admin@s.whatsapp.net', threadId: 'T'),
        );
      }
      final results = await Future.wait([
        for (final id in ids)
          handle(
            ChannelMessage(
              channelType: ChannelType.googlechat,
              senderJid: 'admin@s.whatsapp.net',
              text: '/bind $id',
              metadata: const {'threadName': 'T'},
            ),
            threadBindingStore: store,
          ),
      ]);
      expect(results, unorderedEquals(['executed', 'rejected']));
      await store.load();
      expect(store.lookupByThread('googlechat', 'T')?.targetId, ids[results.indexOf('executed')]);
    });

    test('/unbind preserves a replacement binding that is committing', () async {
      final store = await createBindingStore();
      await taskService.create(
        id: 'a',
        title: 'a',
        description: 'a',
        origin: testWorkOrigin(ChannelType.googlechat, 'admin@s.whatsapp.net', threadId: 'T'),
      );
      final now = DateTime.utc(2026);
      await store.create(
        ThreadBinding.task(channelType: 'googlechat', threadId: 'T', taskId: 'a', createdAt: now, lastActivity: now),
      );
      final replacement = store.create(
        ThreadBinding.run(channelType: 'googlechat', threadId: 'T', runId: 'other', createdAt: now, lastActivity: now),
      );
      await handle(
        ChannelMessage(
          channelType: ChannelType.googlechat,
          senderJid: 'admin@s.whatsapp.net',
          text: '/unbind',
          metadata: const {'threadName': 'T'},
        ),
        threadBindingStore: store,
      );
      await replacement;
      expect(channel.sentMessages.single.$2.text, 'No binding found for this thread.');
      await store.load();
      expect(store.lookupByRun('other'), hasLength(1));
    });

    test('/bind preserves an existing binding and /unbind removes it with full-ID replies', () async {
      const boundId = 'already-bound-task-full-id';
      const otherId = 'other-live-task-full-id';
      for (final id in [boundId, otherId]) {
        await taskService.create(
          id: id,
          title: id,
          description: id,
          configJson: const {'needsWorktree': false},
          autoStart: true,
          origin: testWorkOrigin(ChannelType.googlechat, 'admin@s.whatsapp.net', threadId: 'thread-bound'),
        );
      }
      final store = await createBindingStore();

      final now = DateTime.now();
      await store.create(
        ThreadBinding.task(
          channelType: 'googlechat',
          threadId: 'thread-bound',
          taskId: boundId,
          createdAt: now,
          lastActivity: now,
        ),
      );

      final differentTaskResult = await handle(
        ChannelMessage(
          channelType: ChannelType.googlechat,
          senderJid: 'admin@s.whatsapp.net',
          text: '/bind $otherId',
          metadata: const {'threadName': 'thread-bound'},
        ),
        threadBindingStore: store,
      );

      expect(differentTaskResult, 'rejected');
      expect(store.lookupByThread('googlechat', 'thread-bound')?.targetId, boundId);
      expect(channel.sentMessages.single.$2.text, 'Thread is already bound.');

      channel.sentMessages.clear();
      final sameTaskResult = await handle(
        ChannelMessage(
          channelType: ChannelType.googlechat,
          senderJid: 'admin@s.whatsapp.net',
          text: '/bind $boundId',
          metadata: const {'threadName': 'thread-bound'},
        ),
        threadBindingStore: store,
      );

      expect(sameTaskResult, 'executed');
      expect(store.lookupByThread('googlechat', 'thread-bound')?.targetId, boundId);
      expect(channel.sentMessages.single.$2.text, 'Already bound to task $boundId.');

      channel.sentMessages.clear();
      final unbindResult = await handle(
        ChannelMessage(
          channelType: ChannelType.googlechat,
          senderJid: 'admin@s.whatsapp.net',
          text: '/unbind',
          metadata: const {'threadName': 'thread-bound'},
        ),
        threadBindingStore: store,
      );

      expect(unbindResult, 'executed');
      expect(store.lookupByThread('googlechat', 'thread-bound'), isNull);
      expect(
        channel.sentMessages.single.$2.text,
        'Unbound from task $boundId. Messages here return to normal routing.',
      );

      channel.sentMessages.clear();
      final noBindingResult = await handle(
        ChannelMessage(
          channelType: ChannelType.googlechat,
          senderJid: 'admin@s.whatsapp.net',
          text: '/unbind',
          metadata: const {'threadName': 'thread-bound'},
        ),
        threadBindingStore: store,
      );

      expect(noBindingResult, 'executed');
      expect(channel.sentMessages.single.$2.text, 'No binding found for this thread.');
    });

    test('every /bind reported as success writes a binding the channel can resolve', () async {
      const threadTaskId = 'thread-bindable-task-full-id';
      const groupTaskId = 'group-bindable-task-full-id';
      for (final id in [threadTaskId, groupTaskId]) {
        await taskService.create(
          id: id,
          title: id,
          description: id,
          configJson: const {'needsWorktree': false},
          autoStart: true,
          origin: testWorkOrigin(ChannelType.googlechat, 'spaces/AAAA', threadId: 'spaces/AAAA/threads/CCCC'),
        );
      }
      final store = await createBindingStore();

      ChannelMessage threadMessage(String text) => ChannelMessage(
        channelType: ChannelType.googlechat,
        senderJid: 'admin@s.whatsapp.net',
        groupJid: 'spaces/AAAA',
        text: text,
        metadata: const {'threadName': 'spaces/AAAA/threads/CCCC'},
      );
      ChannelMessage groupMessage(String text) => ChannelMessage(
        channelType: ChannelType.whatsapp,
        senderJid: 'admin@s.whatsapp.net',
        groupJid: '120363000000000000@g.us',
        text: text,
      );

      expect(await handle(threadMessage('/bind $threadTaskId'), threadBindingStore: store), 'executed');
      final threadId = channel.threadedNotifications!.extractThread(threadMessage('follow-up').metadata)!;
      expect(await store.recordTaskReply('googlechat', threadId, DateTime.now()), threadTaskId);

      channel.sentMessages.clear();
      expect(await handle(groupMessage('/bind $groupTaskId'), threadBindingStore: store), 'rejected');
      expect(channel.sentMessages.single.$2.text, 'Cannot bind — this message is not in a thread.');
      expect(store.lookupByTask(groupTaskId), isEmpty);
    });

    test('/bind and /unbind keep a workflow binding without naming the run', () async {
      await taskService.create(
        id: 'task-live',
        title: 'Live',
        description: 'Live',
        configJson: const {'needsWorktree': false},
        autoStart: true,
        origin: testWorkOrigin(ChannelType.googlechat, 'admin@s.whatsapp.net', threadId: 'thread-run'),
      );
      final store = await createBindingStore();
      final now = DateTime.now();
      await store.create(
        ThreadBinding.run(
          channelType: 'googlechat',
          threadId: 'thread-run',
          runId: 'run-7',
          createdAt: now,
          lastActivity: now,
        ),
      );
      ChannelMessage inRunThread(String text) => ChannelMessage(
        channelType: ChannelType.googlechat,
        senderJid: 'admin@s.whatsapp.net',
        text: text,
        metadata: const {'threadName': 'thread-run'},
      );

      expect(await handle(inRunThread('/bind task-live'), threadBindingStore: store), 'rejected');
      expect(channel.sentMessages.single.$2.text, 'Thread is already bound.');

      channel.sentMessages.clear();
      expect(await handle(inRunThread('/unbind'), threadBindingStore: store), 'executed');
      expect(channel.sentMessages.single.$2.text, 'No binding found for this thread.');
      expect(store.lookupByRun('run-7'), hasLength(1), reason: 'only the run ending releases its thread');
      expect(store.lookupByTask('task-live'), isEmpty);
    });

    test('/bind on a channel that declares no thread capability refuses, whatever its metadata holds', () async {
      await taskService.create(
        id: 'task-live',
        title: 'Live',
        description: 'Live',
        configJson: const {'needsWorktree': false},
        autoStart: true,
      );
      final store = await createBindingStore();
      final undeclared = FakeChannel(ownedJids: {'admin@s.whatsapp.net'});

      final result = await ReservedCommandHandler.handle(
        ChannelMessage(
          channelType: ChannelType.whatsapp,
          senderJid: 'admin@s.whatsapp.net',
          text: '/bind task-live',
          metadata: const {'threadName': 'thread-1', 'threadId': 'thread-1'},
        ),
        undeclared,
        governance: allAdminsGovernance,
        turnManagerGetter: () => FakeTurnManager(),
        taskService: taskService,
        eventBus: eventBus,
        sseBroadcast: SseBroadcast(),
        pauseController: pauseController,
        replayPausedTurns: (_) async {},
        threadBindingStore: store,
      );

      expect(result, 'rejected');
      expect(undeclared.sentMessages.single.$2.text, 'Cannot bind — this message is not in a thread.');
      expect(store.lookupByTask('task-live'), isEmpty);
    });

    test('/unbind without thread binding store returns rejected', () async {
      final result = await handle(makeMessage(text: '/unbind'), threadBindingStore: null);

      expect(result, 'rejected');
      expect(channel.sentMessages, hasLength(1));
      expect(channel.sentMessages.first.$2.text, contains('not enabled'));
    });
  });

  group('replies carry where they belong', () {
    ChannelMessage slackMessage(String text, {String? thread}) => ChannelMessage(
      id: 'C1:1.5',
      channelType: ChannelType.slack,
      senderJid: 'U1',
      groupJid: 'C1',
      text: text,
      metadata: {'spaceName': 'C1', threadIdMetadataKey: ?thread},
    );

    test('every reply names the message it answers, and the thread when it came from one', () async {
      for (final text in ['stop!', '/pause', '/resume']) {
        channel.sentMessages.clear();

        await handle(slackMessage(text, thread: '1.0'));

        final response = channel.sentMessages.single.$2;
        expect(response.metadata[sourceMessageIdMetadataKey], 'C1:1.5', reason: text);
        expect(response.metadata[threadIdMetadataKey], '1.0', reason: text);
      }
    });

    test('a message outside a thread yields a reply with no thread key', () async {
      await handle(slackMessage('/pause'));

      expect(channel.sentMessages.single.$2.metadata, {sourceMessageIdMetadataKey: 'C1:1.5'});
    });

    test('/bind and /unbind refusals reach the same place, since a slash payload has no thread', () async {
      final store = await createBindingStore();

      await handle(slackMessage('/bind task-1'), threadBindingStore: store);
      await handle(slackMessage('/unbind'), threadBindingStore: store);

      expect(channel.sentMessages.map((sent) => sent.$2.text), [
        'Cannot bind — this message is not in a thread.',
        'Cannot unbind — this message is not in a thread.',
      ]);
      for (final (_, response) in channel.sentMessages) {
        expect(response.metadata[sourceMessageIdMetadataKey], 'C1:1.5');
      }
    });

    test('a non-admin refusal carries them as well', () async {
      await handle(
        slackMessage('/stop', thread: '1.0'),
        governance: GovernanceConfig(adminSenders: ['admin']),
      );

      expect(channel.sentMessages.single.$2.metadata, {
        sourceMessageIdMetadataKey: 'C1:1.5',
        threadIdMetadataKey: '1.0',
      });
    });
  });

  group('refusal audit', () {
    final governance = GovernanceConfig(adminSenders: ['admin@s.whatsapp.net', 'UADMIN']);
    const commands = ['/stop', '/pause', '/resume', '/bind task-1', '/unbind', 'stop!'];

    late Directory auditDir;
    late GuardAuditLogger auditLogger;

    setUp(() async {
      auditDir = await Directory.systemTemp.createTemp('reserved-audit-test-');
      addTearDown(() => auditDir.delete(recursive: true));
      auditLogger = GuardAuditLogger(dataDir: auditDir.path);
    });

    Future<String?> handleAudited(ChannelMessage message, {GuardAuditLogger? logger}) => ReservedCommandHandler.handle(
      message,
      channel,
      governance: governance,
      turnManagerGetter: () => FakeTurnManager(),
      taskService: taskService,
      eventBus: eventBus,
      sseBroadcast: SseBroadcast(),
      pauseController: pauseController,
      replayPausedTurns: (_) async {},
      threadBindingStore: null,
      auditLogger: logger ?? auditLogger,
    );

    Future<List<Map<String, dynamic>>> entries() async {
      await auditLogger.flush();
      final file = File(auditLogger.auditFilePath);
      if (!file.existsSync()) return const [];
      return [
        for (final line in file.readAsLinesSync())
          if (line.isNotEmpty) jsonDecode(line) as Map<String, dynamic>,
      ];
    }

    ChannelMessage from(ChannelType type, String sender, String text) => ChannelMessage(
      channelType: type,
      senderJid: sender,
      groupJid: type == ChannelType.slack ? 'C1' : null,
      text: text,
    );

    for (final (type, sender, admin) in [
      (ChannelType.slack, 'U9', 'UADMIN'),
      (ChannelType.whatsapp, 'user@s.whatsapp.net', 'admin@s.whatsapp.net'),
    ]) {
      test('every refused command on ${type.name} writes exactly one entry, and the admin writes none', () async {
        for (final command in commands) {
          expect(await handleAudited(from(type, sender, command)), 'rejected', reason: command);
        }
        expect(await handleAudited(from(type, admin, '/pause')), 'executed');

        final written = await entries();
        expect(written, hasLength(commands.length));
        for (final (index, entry) in written.indexed) {
          expect(entry['guard'], 'ReservedCommand');
          expect(entry['hook'], 'channel_command');
          expect(entry['verdict'], 'block');
          expect(entry['decision'], 'deny');
          expect(entry['tool'], commands[index].split(' ').first, reason: 'the command without its arguments');
          expect(entry['channel'], type.name);
          expect(entry['peerId'], sender);
          expect(entry['principal'], sender);
          expect(entry['reason'], 'Only admin senders can use this command.');
        }
        expect(channel.sentMessages.where((sent) => sent.$2.text.contains('Only admin senders')), hasLength(6));
      });
    }

    test('arguments never reach the audit entry', () async {
      await handleAudited(from(ChannelType.slack, 'U9', '/bind secret-task-id'));

      expect((await entries()).single.toString(), isNot(contains('secret-task-id')));
    });

    test('a failing audit write is logged and the refusal reply is still sent', () async {
      final failing = _FailingAuditLogger();

      final result = await handleAudited(from(ChannelType.slack, 'U9', '/stop'), logger: failing);

      expect(result, 'rejected');
      expect(failing.attempts, 1);
      expect(channel.sentMessages.single.$2.text, contains('Only admin senders'));
    });

    test('the audit entry is written before the refusal is sent', () async {
      final order = <String>[];
      final ordered = _OrderRecordingAuditLogger(order);
      final recordingChannel = _OrderRecordingChannel(order);

      await ReservedCommandHandler.handle(
        from(ChannelType.slack, 'U9', '/stop'),
        recordingChannel,
        governance: governance,
        turnManagerGetter: () => FakeTurnManager(),
        taskService: taskService,
        eventBus: eventBus,
        sseBroadcast: SseBroadcast(),
        pauseController: pauseController,
        replayPausedTurns: (_) async {},
        threadBindingStore: null,
        auditLogger: ordered,
      );

      expect(order, ['audit', 'send']);
    });

    test('with no logger the refusal behaves as before', () async {
      final result = await ReservedCommandHandler.handle(
        from(ChannelType.slack, 'U9', '/stop'),
        channel,
        governance: governance,
        turnManagerGetter: () => FakeTurnManager(),
        taskService: taskService,
        eventBus: eventBus,
        sseBroadcast: SseBroadcast(),
        pauseController: pauseController,
        replayPausedTurns: (_) async {},
        threadBindingStore: null,
      );

      expect(result, 'rejected');
      expect(channel.sentMessages, hasLength(1));
    });
  });
}

class _FailingAuditLogger extends GuardAuditLogger {
  new() : super();

  int attempts = 0;

  @override
  Future<void> writeEntry(AuditEntry entry) async {
    attempts++;
    throw const FileSystemException('disk full');
  }
}

class _OrderRecordingAuditLogger extends GuardAuditLogger {
  new(this.order) : super();

  final List<String> order;

  @override
  Future<void> writeEntry(AuditEntry entry) async {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    order.add('audit');
  }
}

class _OrderRecordingChannel extends FakeChannel {
  new(this.order) : super(ownsAllJids: true);

  final List<String> order;

  @override
  Future<void> sendMessage(String recipientJid, ChannelResponse response) async {
    order.add('send');
  }
}
