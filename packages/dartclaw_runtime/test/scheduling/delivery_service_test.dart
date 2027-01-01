import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:async/async.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/src/api/sse_broadcast.dart';
import 'package:dartclaw_runtime/src/scheduling/delivery.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../turn_runner_test_support.dart' show dailyLogText;

void main() {
  group('DeliveryService', () {
    late Directory tempDir;
    late String workspaceDir;
    late SessionService sessions;
    late MessageService messages;
    late MemoryFileService memoryFile;
    late SseBroadcast sseBroadcast;
    late List<String> continuityResets;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('delivery-service-test-');
      workspaceDir = p.join(tempDir.path, 'workspace');
      Directory(workspaceDir).createSync(recursive: true);
      sessions = SessionService(baseDir: tempDir.path);
      messages = MessageService(baseDir: tempDir.path);
      memoryFile = MemoryFileService(corpusService: MemoryCorpusService(workspaceDir: workspaceDir));
      sseBroadcast = SseBroadcast();
      continuityResets = [];
    });

    tearDown(() async {
      await memoryFile.corpusService.close();
      await messages.dispose();
      await sseBroadcast.dispose();
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('announce broadcasts to SSE clients', () async {
      final controller = sseBroadcast.subscribe();
      final service = _makeService(sessions: sessions, sseBroadcast: sseBroadcast, channels: const []);

      await service.deliver(mode: DeliveryMode.announce, jobId: 'job-1', result: 'scheduled summary');

      final frame = await _nextSseFrame(controller);
      expect(frame, isNotNull);
      expect(frame, startsWith('event: announce\n'));

      final dataLine = frame!.split('\n').firstWhere((line) => line.startsWith('data: '));
      final payload = jsonDecode(dataLine.substring(6)) as Map<String, dynamic>;
      expect(payload['jobId'], 'job-1');
      expect(payload['result'], 'scheduled summary');
      expect(DateTime.parse(payload['timestamp'] as String), isA<DateTime>());
    });

    test('announce sends to DM contacts on active channels', () async {
      const whatsappPeer = 'dm/contact/one@s.whatsapp.net';
      const signalPeer = 'signal/+46700000000';

      await _createChannelSession(
        sessions,
        SessionKey.dmPerChannelContact(channelType: ChannelType.whatsapp.name, peerId: whatsappPeer),
      );
      await _createChannelSession(sessions, SessionKey.dmPerContact(peerId: signalPeer));

      final whatsapp = FakeChannel(type: ChannelType.whatsapp, ownedJids: {whatsappPeer});
      final signal = FakeChannel(type: ChannelType.signal, ownedJids: {signalPeer});
      final service = _makeService(sessions: sessions, sseBroadcast: sseBroadcast, channels: [whatsapp, signal]);

      await service.deliver(mode: DeliveryMode.announce, jobId: 'job-2', result: 'hello channels');

      expect(whatsapp.sentMessages, hasLength(1));
      expect(whatsapp.sentMessages.single.$1, whatsappPeer);
      expect(whatsapp.sentMessages.single.$2.text, 'hello channels');

      expect(signal.sentMessages, hasLength(1));
      expect(signal.sentMessages.single.$1, signalPeer);
      expect(signal.sentMessages.single.$2.text, 'hello channels');
    });

    test('channel announcements and attachments require a verified serving writer', () async {
      const peerId = 'signal/+46700000000';
      final session = await _createChannelSession(sessions, SessionKey.dmPerContact(peerId: peerId));
      final sink = FakeChannel(type: ChannelType.signal, ownedJids: {peerId});
      final service = _makeService(
        writer: PostgresInterlock(),
        sessions: sessions,
        sseBroadcast: sseBroadcast,
        channels: [sink],
        messages: messages,
      );

      await service.deliver(mode: DeliveryMode.announce, jobId: 'refused', result: 'quarantined');
      final report = await service.deliverMedia(mediaPath: 'quarantined.png');

      expect(sink.sentMessages, isEmpty);
      expect(report.attempted, 0);
      expect(await messages.getMessages(session.id), isEmpty);
    });

    test('announce applies channel formatting and delivers every chunk', () async {
      const signalPeer = 'signal/+46700000000';
      await _createChannelSession(
        sessions,
        SessionKey.dmPerChannelContact(channelType: ChannelType.signal.name, peerId: signalPeer),
      );
      final signal = FakeChannel(
        type: ChannelType.signal,
        ownedJids: {signalPeer},
        responseFormatter: (text) => [
          ChannelResponse(text: 'formatted:$text:1'),
          ChannelResponse(text: 'formatted:$text:2'),
        ],
      );
      final service = _makeService(sessions: sessions, sseBroadcast: sseBroadcast, channels: [signal]);

      await service.deliver(mode: DeliveryMode.announce, jobId: 'job-formatted', result: '**scheduled**');

      expect(signal.sentMessages.map((entry) => entry.$2.text), [
        'formatted:**scheduled**:1',
        'formatted:**scheduled**:2',
      ]);
    });

    test('announce skips dmShared sessions with no peerId', () async {
      await _createChannelSession(sessions, SessionKey.dmShared());

      final whatsapp = FakeChannel(type: ChannelType.whatsapp, ownedJids: {'dm/contact/one@s.whatsapp.net'});
      final service = _makeService(sessions: sessions, sseBroadcast: sseBroadcast, channels: [whatsapp]);

      await service.deliver(mode: DeliveryMode.announce, jobId: 'job-3', result: 'hello');

      expect(whatsapp.sentMessages, isEmpty);
    });

    test(
      'announce reads a thread session through the session-key decoder and skips it, whatever the channel',
      () async {
        await _createChannelSession(
          sessions,
          SessionKey.dmPerChannelContact(
            channelType: ChannelType.slack.name,
            peerId: 'U1',
            threadId: '1700000000.000100',
          ),
        );
        await _createChannelSession(
          sessions,
          SessionKey.dmPerChannelContact(channelType: ChannelType.slack.name, peerId: 'U2'),
        );
        await _createChannelSession(sessions, SessionKey.dmPerContact(peerId: 'U3', threadId: '1.5'));
        final slack = FakeChannel(type: ChannelType.slack, ownsAllJids: true);
        final service = _makeService(sessions: sessions, sseBroadcast: sseBroadcast, channels: [slack]);

        await service.deliver(mode: DeliveryMode.announce, jobId: 'job-threads', result: 'hello');

        expect(slack.sentMessages.map((entry) => entry.$1), [
          'U2',
        ], reason: 'a thread session is no conversation of its own to announce into');
      },
    );

    test('announce handles channel sendMessage failure gracefully', () async {
      const failingPeer = 'dm/contact/fail@s.whatsapp.net';
      const deliveredPeer = 'signal/+46700000001';

      await _createChannelSession(
        sessions,
        SessionKey.dmPerChannelContact(channelType: ChannelType.whatsapp.name, peerId: failingPeer),
      );
      await _createChannelSession(sessions, SessionKey.dmPerContact(peerId: deliveredPeer));

      final failingChannel = FakeChannel(type: ChannelType.whatsapp, ownedJids: {failingPeer})..throwOnSend = true;
      final signal = FakeChannel(type: ChannelType.signal, ownedJids: {deliveredPeer});
      final service = _makeService(sessions: sessions, sseBroadcast: sseBroadcast, channels: [failingChannel, signal]);

      await service.deliver(mode: DeliveryMode.announce, jobId: 'job-4', result: 'best effort');

      expect(failingChannel.sentMessages, isEmpty);
      expect(signal.sentMessages, hasLength(1));
      expect(signal.sentMessages.single.$1, deliveredPeer);
      expect(signal.sentMessages.single.$2.text, 'best effort');
    });

    test('announce stops a failed multipart target and continues with later targets', () async {
      const failingPeer = 'dm/contact/partial@s.whatsapp.net';
      const deliveredPeer = 'signal/+46700000002';
      await _createChannelSession(
        sessions,
        SessionKey.dmPerChannelContact(channelType: ChannelType.whatsapp.name, peerId: failingPeer),
      );
      await _createChannelSession(sessions, SessionKey.dmPerContact(peerId: deliveredPeer));
      final failingChannel = _SecondChunkFailureChannel(ownedJids: {failingPeer});
      final signal = FakeChannel(type: ChannelType.signal, ownedJids: {deliveredPeer});
      final service = _makeService(sessions: sessions, sseBroadcast: sseBroadcast, channels: [failingChannel, signal]);

      await service.deliver(mode: DeliveryMode.announce, jobId: 'job-partial', result: 'multipart');

      expect(failingChannel.sentMessages.map((entry) => entry.$2.text), ['multipart:1']);
      expect(signal.sentMessages.single.$2.text, 'multipart');
    });

    test('announce works with no channels registered', () async {
      await _createChannelSession(
        sessions,
        SessionKey.dmPerChannelContact(channelType: ChannelType.whatsapp.name, peerId: 'dm/contact/one@s.whatsapp.net'),
      );

      final controller = sseBroadcast.subscribe();
      final service = _makeService(sessions: sessions, sseBroadcast: sseBroadcast, channels: const []);

      await service.deliver(mode: DeliveryMode.announce, jobId: 'job-5', result: 'sse only');

      final frame = await _nextSseFrame(controller);
      expect(frame, isNotNull);
      expect(frame, contains('event: announce'));
    });

    test('announce works with no active DM sessions', () async {
      await _createChannelSession(
        sessions,
        SessionKey.groupShared(channelType: ChannelType.whatsapp.name, groupId: 'groups/room-1'),
      );

      final whatsapp = FakeChannel(type: ChannelType.whatsapp, ownedJids: {'groups/room-1'});
      final service = _makeService(sessions: sessions, sseBroadcast: sseBroadcast, channels: [whatsapp]);

      await service.deliver(mode: DeliveryMode.announce, jobId: 'job-6', result: 'group only');

      expect(whatsapp.sentMessages, isEmpty);
    });

    test('an announcement counts as delivered only when a web client or a DM recipient got it', () async {
      const reachable = 'signal/+46700000010';
      Future<DeliveryOutcome> announce(List<Channel> channels) => _makeService(
        sessions: sessions,
        sseBroadcast: sseBroadcast,
        channels: channels,
      ).deliver(mode: DeliveryMode.announce, jobId: 'job', result: 'summary');

      expect(await announce(const []), DeliveryOutcome.undelivered);
      await _createChannelSession(
        sessions,
        SessionKey.dmPerChannelContact(channelType: ChannelType.signal.name, peerId: reachable),
      );
      // No send was attempted, so there is nothing for the operator to reconcile.
      expect(await announce(const []), DeliveryOutcome.undelivered);
      final signal = FakeChannel(type: ChannelType.signal, ownedJids: {reachable});
      expect(await announce([signal]), DeliveryOutcome.delivered);
      signal.throwOnSend = true;
      expect(await announce([signal]), DeliveryOutcome.uncertain);

      final page = sseBroadcast.subscribe();
      expect(await announce(const []), DeliveryOutcome.delivered);
      await page.stream.listen((_) {}).cancel();
      expect(await announce(const []), DeliveryOutcome.undelivered);
    });

    test('webhook delivery unchanged', () async {
      final receivedPayload = Completer<Map<String, dynamic>>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await server.close(force: true);
      });

      unawaited(
        server.listen((request) async {
          final body = await utf8.decoder.bind(request).join();
          receivedPayload.complete(jsonDecode(body) as Map<String, dynamic>);
          request.response.statusCode = HttpStatus.noContent;
          await request.response.close();
        }).asFuture<void>(),
      );

      final service = _makeService(sessions: sessions, sseBroadcast: sseBroadcast, channels: const []);
      await service.deliver(
        mode: DeliveryMode.webhook,
        jobId: 'job-7',
        result: 'webhook body',
        webhookUrl: 'http://${server.address.host}:${server.port}/hook',
      );

      final payload = await receivedPayload.future.timeout(const Duration(seconds: 1));
      expect(payload['job_id'], 'job-7');
      expect(payload['result'], 'webhook body');
      expect(DateTime.parse(payload['timestamp'] as String), isA<DateTime>());
    });

    test('none delivery unchanged', () async {
      const peerId = 'dm/contact/none@s.whatsapp.net';
      await _createChannelSession(
        sessions,
        SessionKey.dmPerChannelContact(channelType: ChannelType.whatsapp.name, peerId: peerId),
      );

      final controller = sseBroadcast.subscribe();
      final whatsapp = FakeChannel(type: ChannelType.whatsapp, ownedJids: {peerId});
      final service = _makeService(sessions: sessions, sseBroadcast: sseBroadcast, channels: [whatsapp]);

      await service.deliver(mode: DeliveryMode.none, jobId: 'job-8', result: 'ignore me');

      expect(whatsapp.sentMessages, isEmpty);
      expect(await _nextSseFrame(controller), isNull);
    });

    test('announce records the delivered result in every DM session it reached', () async {
      const whatsappPeer = 'dm/contact/one@s.whatsapp.net';
      const signalPeer = 'signal/+46700000000';
      final whatsappSession = await _createChannelSession(
        sessions,
        SessionKey.dmPerChannelContact(channelType: ChannelType.whatsapp.name, peerId: whatsappPeer),
      );
      final signalSession = await _createChannelSession(sessions, SessionKey.dmPerContact(peerId: signalPeer));

      final service = _makeService(
        sessions: sessions,
        sseBroadcast: sseBroadcast,
        channels: [
          FakeChannel(type: ChannelType.whatsapp, ownedJids: {whatsappPeer}),
          FakeChannel(type: ChannelType.signal, ownedJids: {signalPeer}),
        ],
        messages: messages,
        memoryFile: memoryFile,
        resetSessionContinuity: (sessionId) async => continuityResets.add(sessionId),
      );

      await service.deliver(mode: DeliveryMode.announce, jobId: 'job-record', result: 'the announced text');

      for (final session in [whatsappSession, signalSession]) {
        final recorded = await messages.getMessages(session.id);
        expect(recorded, hasLength(1), reason: 'session ${session.id} should hold exactly one announce record');
        expect(recorded.single.role, 'assistant');
        expect(recorded.single.content, 'the announced text');
        expect(jsonDecode(recorded.single.metadata!), {'jobId': 'job-record', 'origin': 'announce'});
      }
      expect(continuityResets, unorderedEquals([whatsappSession.id, signalSession.id]));
    });

    for (final hasPlainPeer in [true, false]) {
      test('announce skips filtered DMs and keeps SSE (plain peer: $hasPlainPeer)', () async {
        const plain = '+46700000001';
        const filtered = '+46700000002';
        const publicOnly = '+46700000003';
        final rows = GroupConfigResolver.fromChannelEntries(
          {},
          dms: {
            ChannelType.whatsapp: [
              const GroupEntry(id: plain),
              GroupEntry(
                id: filtered,
                agent: 'eng-helper',
                domains: DomainLabels.parse(['eng'], field: 'domains'),
              ),
              const GroupEntry(id: publicOnly, agent: 'eng-helper', domains: DomainLabels.empty),
            ],
          },
        );
        final active = [if (hasPlainPeer) plain, filtered, publicOnly];
        final byPeer = {
          for (final peer in active)
            peer: await _createChannelSession(
              sessions,
              SessionKey.dmPerChannelContact(channelType: 'whatsapp', peerId: peer),
            ),
        };
        final whatsapp = FakeChannel(type: ChannelType.whatsapp, ownedJids: active.toSet());
        final sse = sseBroadcast.subscribe();
        final service = _makeService(
          sessions: sessions,
          sseBroadcast: sseBroadcast,
          channels: [whatsapp],
          rows: rows,
          messages: messages,
        );
        await service.deliver(mode: DeliveryMode.announce, jobId: 'summary', result: 'owner summary');
        expect(await _nextSseFrame(sse), startsWith('event: announce\n'));
        expect(whatsapp.sentMessages.map((sent) => sent.$1), [if (hasPlainPeer) plain]);
        for (final entry in byPeer.entries) {
          expect(
            (await messages.getMessages(entry.value.id)).map((message) => message.content),
            entry.key == plain ? ['owner summary'] : isEmpty,
          );
        }
      });
    }

    test('announce records nothing for a target whose send failed', () async {
      const failingPeer = 'dm/contact/fail@s.whatsapp.net';
      const deliveredPeer = 'signal/+46700000001';
      final failingSession = await _createChannelSession(
        sessions,
        SessionKey.dmPerChannelContact(channelType: ChannelType.whatsapp.name, peerId: failingPeer),
      );
      final deliveredSession = await _createChannelSession(sessions, SessionKey.dmPerContact(peerId: deliveredPeer));

      final service = _makeService(
        sessions: sessions,
        sseBroadcast: sseBroadcast,
        channels: [
          FakeChannel(type: ChannelType.whatsapp, ownedJids: {failingPeer})..throwOnSend = true,
          FakeChannel(type: ChannelType.signal, ownedJids: {deliveredPeer}),
        ],
        messages: messages,
        memoryFile: memoryFile,
        resetSessionContinuity: (sessionId) async => continuityResets.add(sessionId),
      );

      await service.deliver(mode: DeliveryMode.announce, jobId: 'job-failed-send', result: 'best effort');

      expect(await messages.getMessages(failingSession.id), isEmpty);
      expect(await messages.getMessages(deliveredSession.id), hasLength(1));
      expect(continuityResets, [deliveredSession.id]);
    });

    test('an SSE-only announce records no message and no daily-log entry', () async {
      final service = _makeService(
        sessions: sessions,
        sseBroadcast: sseBroadcast,
        channels: const [],
        messages: messages,
        memoryFile: memoryFile,
        resetSessionContinuity: (sessionId) async => continuityResets.add(sessionId),
      );

      await service.deliver(mode: DeliveryMode.announce, jobId: 'job-sse-only', result: 'nobody reachable');

      expect(continuityResets, isEmpty);
      expect(_readDailyLog(workspaceDir), isNull);
    });

    test('a busy session continuity reset leaves the record and the delivery standing', () async {
      const peerId = 'signal/+46700000003';
      final session = await _createChannelSession(sessions, SessionKey.dmPerContact(peerId: peerId));
      final signal = FakeChannel(type: ChannelType.signal, ownedJids: {peerId});
      final service = _makeService(
        sessions: sessions,
        sseBroadcast: sseBroadcast,
        channels: [signal],
        messages: messages,
        memoryFile: memoryFile,
        resetSessionContinuity: (sessionId) async => throw BusyTurnException('turn in progress', isSameSession: true),
      );

      await service.deliver(mode: DeliveryMode.announce, jobId: 'job-busy', result: 'delivered anyway');

      expect(signal.sentMessages, hasLength(1));
      expect(await messages.getMessages(session.id), hasLength(1));
      expect(_readDailyLog(workspaceDir), contains('Announce: job-busy'));
    });

    test('announce appends one redacted daily-log record per fire', () async {
      const whatsappPeer = 'dm/contact/one@s.whatsapp.net';
      const signalPeer = 'signal/+46700000004';
      await _createChannelSession(
        sessions,
        SessionKey.dmPerChannelContact(channelType: ChannelType.whatsapp.name, peerId: whatsappPeer),
      );
      await _createChannelSession(sessions, SessionKey.dmPerContact(peerId: signalPeer));

      final service = _makeService(
        sessions: sessions,
        sseBroadcast: sseBroadcast,
        channels: [
          FakeChannel(type: ChannelType.whatsapp, ownedJids: {whatsappPeer}),
          FakeChannel(type: ChannelType.signal, ownedJids: {signalPeer}),
        ],
        messages: messages,
        memoryFile: memoryFile,
        redactor: MessageRedactor(extraPatterns: ['TOPSECRETVALUE']),
      );

      await service.deliver(
        mode: DeliveryMode.announce,
        jobId: 'job-log',
        result: 'summary with TOPSECRETVALUE inside',
      );

      final log = _readDailyLog(workspaceDir);
      expect(log, isNotNull);
      expect(RegExp(r'^## \d{2}:\d{2} — "Announce: job-log"$', multiLine: true).allMatches(log!), hasLength(1));
      expect(log, contains('**User**: "(scheduled)"'));
      expect(log, contains('**Tools**: []'));
      expect(log, contains('TOPSECR***'));
      expect(log, isNot(contains('TOPSECRETVALUE')));
    });

    test('webhook and none deliveries record nothing', () async {
      const peerId = 'signal/+46700000005';
      final session = await _createChannelSession(sessions, SessionKey.dmPerContact(peerId: peerId));
      final signal = FakeChannel(type: ChannelType.signal, ownedJids: {peerId});
      final service = _makeService(
        sessions: sessions,
        sseBroadcast: sseBroadcast,
        channels: [signal],
        messages: messages,
        memoryFile: memoryFile,
        resetSessionContinuity: (sessionId) async => continuityResets.add(sessionId),
      );

      await service.deliver(mode: DeliveryMode.none, jobId: 'job-none', result: 'ignore me');
      await service.deliver(
        mode: DeliveryMode.webhook,
        jobId: 'job-webhook',
        result: 'posted elsewhere',
        webhookUrl: 'http://127.0.0.1:1/hook',
      );

      expect(await messages.getMessages(session.id), isEmpty);
      expect(continuityResets, isEmpty);
      expect(_readDailyLog(workspaceDir), isNull);
    });
  });
}

class _SecondChunkFailureChannel extends FakeChannel {
  new({required super.ownedJids})
    : super(
        type: ChannelType.whatsapp,
        responseFormatter: (text) => [
          ChannelResponse(text: '$text:1'),
          ChannelResponse(text: '$text:2'),
          ChannelResponse(text: '$text:3'),
        ],
      );

  var _sendCount = 0;

  @override
  Future<void> sendMessage(String recipientJid, ChannelResponse response) async {
    _sendCount += 1;
    if (_sendCount == 2) throw StateError('second chunk failed');
    await super.sendMessage(recipientJid, response);
  }
}

DeliveryService _makeService({
  PostgresInterlock? writer,
  required SessionService sessions,
  required SseBroadcast sseBroadcast,
  required List<Channel> channels,
  GroupConfigResolver? rows,
  MessageService? messages,
  MemoryFileService? memoryFile,
  MessageRedactor? redactor,
  Future<void> Function(String sessionId)? resetSessionContinuity,
}) {
  final manager = ChannelManager(
    writer: writer,
    queue: MessageQueue(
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
      }) async => 'ok',
    ),
    config: const ChannelConfig.defaults(),
    groupConfigResolver: rows,
  );
  for (final channel in channels) {
    manager.registerChannel(channel);
  }
  addTearDown(manager.dispose);
  return DeliveryService(
    channelManager: manager,
    sseBroadcast: sseBroadcast,
    sessions: sessions,
    messages: messages,
    memoryFile: memoryFile,
    redactor: redactor,
    resetSessionContinuity: resetSessionContinuity,
  );
}

Future<Session> _createChannelSession(SessionService sessions, String channelKey) {
  return sessions.getOrCreateByKey(channelKey, type: SessionType.channel);
}

String? _readDailyLog(String workspaceDir) {
  final date = DateTime.now().toUtc().toIso8601String().substring(0, 10);
  final file = File(p.join(workspaceDir, 'memory', '$date.md'));
  return file.existsSync() ? dailyLogText(file) : null;
}

Future<String?> _nextSseFrame(StreamController<List<int>> controller) async {
  final queue = StreamQueue(controller.stream);
  try {
    while (await queue.hasNext.timeout(const Duration(milliseconds: 150), onTimeout: () => false)) {
      final frame = utf8.decode(await queue.next);
      if (frame != ': connected\n\n') return frame;
    }
    return null;
  } finally {
    await queue.cancel(immediate: true);
  }
}
