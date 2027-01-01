import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/runtime/reserved_command_handler.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnManager;
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:test/test.dart';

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

  Future<String?> handle(ChannelMessage message, {GovernanceConfig? governance}) {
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
    );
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

      for (final command in ['/stop', '/pause', '/resume']) {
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

      for (final text in ['/pausenow', '/resumes', '/stopwatch']) {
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
    const commands = ['/stop', '/pause', '/resume', 'stop!'];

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
        expect(
          channel.sentMessages.where((sent) => sent.$2.text.contains('Only admin senders')),
          hasLength(commands.length),
        );
      });
    }

    test('arguments never reach the audit entry', () async {
      await handleAudited(from(ChannelType.slack, 'U9', '/stop secret-task-id'));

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
