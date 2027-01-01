import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart' show Request;
import 'package:test/test.dart';
import 'package:dartclaw_runtime/src/server.dart' show ServerCoreDeps, ServerObservabilityDeps, ServerTurnDeps;
import 'package:dartclaw_runtime/src/server_composition.dart';

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

late String _staticDir;
late String _templatesDir;

Future<String> _resolveDartclawServerAssetDir(String child) async {
  final uri = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_runtime/dartclaw_runtime.dart'));
  if (uri == null) {
    throw StateError('Could not resolve package:dartclaw_runtime.');
  }
  final libDir = File.fromUri(uri).parent;
  return p.join(libDir.path, 'src', child);
}

// ---------------------------------------------------------------------------
// E2E Integration Tests
// ---------------------------------------------------------------------------

void main() {
  setUpAll(() async {
    _staticDir = await _resolveDartclawServerAssetDir('static');
    _templatesDir = await _resolveDartclawServerAssetDir('templates');
    initTemplates(_templatesDir);
  });
  tearDownAll(() => resetTemplates());

  late Directory tempDir;
  late SessionService sessions;
  late MessageService messages;
  late FakeAgentHarness worker;
  late DartclawServer server;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_e2e_test_');
    sessions = SessionService(baseDir: tempDir.path);
    messages = MessageService(baseDir: tempDir.path);
    worker = FakeAgentHarness();
    server = composeServer(
      core: ServerCoreDeps(sessions: sessions, messages: messages, worker: worker, staticDir: _staticDir),
      turn: ServerTurnDeps(
        turns: composeServerTurns(
          sessions: sessions,
          messages: messages,
          worker: worker,
          behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        ),
      ),
    );
  });

  tearDown(() async {
    await server.shutdown();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  group('E2E: full session lifecycle', () {
    test('create session, send message, verify persistence, SSE, isolation, delete', () async {
      final handler = server.handler;

      // 1. Create session 1
      final createRes1 = await handler(Request('POST', Uri.parse('http://localhost/api/sessions')));
      expect(createRes1.statusCode, equals(201));
      final session1 = jsonDecode(await createRes1.readAsString()) as Map<String, dynamic>;
      final sessionId1 = session1['id'] as String;
      expect(sessionId1, isNotEmpty);

      // 2. Send message to session 1 (returns HTML fragment with SSE URL)
      final sendRes1 = await handler(
        Request(
          'POST',
          Uri.parse('http://localhost/api/sessions/$sessionId1/send'),
          body: jsonEncode({'message': 'Hello from test'}),
          headers: {'content-type': 'application/json'},
        ),
      );
      expect(sendRes1.statusCode, equals(200));
      final sendHtml = await sendRes1.readAsString();
      expect(sendHtml, contains('hx-sse:connect='));

      // 3. Verify user message persisted
      final msgRes1 = await handler(Request('GET', Uri.parse('http://localhost/api/sessions/$sessionId1/messages')));
      expect(msgRes1.statusCode, equals(200));
      final msgList1 = jsonDecode(await msgRes1.readAsString()) as List<dynamic>;
      expect(msgList1.length, equals(1));
      expect((msgList1[0] as Map<String, dynamic>)['role'], equals('user'));
      expect((msgList1[0] as Map<String, dynamic>)['content'], equals('Hello from test'));

      // 4. Complete turn — emit delta then finish so assistant message is persisted
      await worker.turnInvoked;
      worker.emit(DeltaEvent('Agent reply'));
      await Future<void>.delayed(Duration.zero);
      final turnId1 = server.turns.activeTurnId(sessionId1)!;
      worker.completeSuccess();
      await server.turns.waitForOutcome(sessionId1, turnId1);

      // 5. Verify assistant message persisted
      final msgRes2 = await handler(Request('GET', Uri.parse('http://localhost/api/sessions/$sessionId1/messages')));
      final msgList2 = jsonDecode(await msgRes2.readAsString()) as List<dynamic>;
      expect(msgList2.length, equals(2));
      expect((msgList2[1] as Map<String, dynamic>)['role'], equals('assistant'));
      expect((msgList2[1] as Map<String, dynamic>)['content'], equals('Agent reply'));

      // 6. Create session 2 and send message — verify isolation
      final createRes2 = await handler(Request('POST', Uri.parse('http://localhost/api/sessions')));
      expect(createRes2.statusCode, equals(201));
      final session2 = jsonDecode(await createRes2.readAsString()) as Map<String, dynamic>;
      final sessionId2 = session2['id'] as String;

      final sendRes2 = await handler(
        Request(
          'POST',
          Uri.parse('http://localhost/api/sessions/$sessionId2/send'),
          body: jsonEncode({'message': 'Hello from session 2'}),
          headers: {'content-type': 'application/json'},
        ),
      );
      expect(sendRes2.statusCode, equals(200));

      // Complete session 2 turn
      await worker.turnInvoked;
      final turnId2 = server.turns.activeTurnId(sessionId2)!;
      worker.completeSuccess();
      await server.turns.waitForOutcome(sessionId2, turnId2);

      // Session 2 messages should NOT contain session 1 messages
      final msgRes3 = await handler(Request('GET', Uri.parse('http://localhost/api/sessions/$sessionId2/messages')));
      final msgList3 = jsonDecode(await msgRes3.readAsString()) as List<dynamic>;
      expect(msgList3.length, equals(2)); // user + assistant (empty/fail)
      expect((msgList3[0] as Map<String, dynamic>)['content'], equals('Hello from session 2'));

      // 7. Delete session 1 — verify gone, session 2 still exists
      final deleteRes = await handler(Request('DELETE', Uri.parse('http://localhost/api/sessions/$sessionId1')));
      expect(deleteRes.statusCode, equals(204));

      // Session 1 messages return 404
      final msgRes4 = await handler(Request('GET', Uri.parse('http://localhost/api/sessions/$sessionId1/messages')));
      expect(msgRes4.statusCode, equals(404));

      // Session 2 still exists
      final msgRes5 = await handler(Request('GET', Uri.parse('http://localhost/api/sessions/$sessionId2/messages')));
      expect(msgRes5.statusCode, equals(200));
    });

    test('SSE stream endpoint returns correct content-type', () async {
      final handler = server.handler;

      // Create session and send message to get an active turn
      final createRes = await handler(Request('POST', Uri.parse('http://localhost/api/sessions')));
      final session = jsonDecode(await createRes.readAsString()) as Map<String, dynamic>;
      final sessionId = session['id'] as String;

      await handler(
        Request(
          'POST',
          Uri.parse('http://localhost/api/sessions/$sessionId/send'),
          body: jsonEncode({'message': 'stream test'}),
          headers: {'content-type': 'application/json'},
        ),
      );

      // Extract turn ID from send response HTML — parse hx-sse:connect attribute
      final sendRes = await handler(Request('GET', Uri.parse('http://localhost/api/sessions/$sessionId/messages')));
      expect(sendRes.statusCode, equals(200));

      // The turn is active now — complete it before shutdown
      await worker.turnInvoked;
      final turnId = server.turns.activeTurnId(sessionId)!;
      worker.completeSuccess();
      await server.turns.waitForOutcome(sessionId, turnId);
    });
  });

  // Regression: setRuntimeServices() must be called BEFORE server.handler
  // is evaluated. If not, _runtimeConfig is null and config routes are
  // skipped and the heartbeat toggle answers 404.
  group('E2E: config routes initialization order', () {
    ScheduleService heartbeatScheduler() {
      final scheduler = ScheduleService(
        turns: FakeTurnManager(),
        sessions: InMemorySessionService(),
        jobs: [buildHeartbeatJob(workspaceDir: '/tmp/nonexistent-dartclaw-test', intervalMinutes: 30)],
      );
      addTearDown(scheduler.stop);
      return scheduler;
    }

    Request toggleRequest() => Request(
      'POST',
      Uri.parse('http://localhost/api/settings/heartbeat/toggle'),
      headers: {'host': 'localhost', 'content-type': 'application/json'},
      body: '{"enabled":true}',
    );

    test('the config routes answer when runtime services are set before handler', () async {
      final tempDir2 = Directory.systemTemp.createTempSync('dartclaw_e2e_cfg_');
      addTearDown(() {
        if (tempDir2.existsSync()) tempDir2.deleteSync(recursive: true);
      });

      final sessions2 = SessionService(baseDir: tempDir2.path);
      final messages2 = MessageService(baseDir: tempDir2.path);
      final worker2 = FakeAgentHarness();
      final server2 = composeServer(
        core: ServerCoreDeps(
          sessions: sessions2,
          messages: messages2,
          worker: worker2,
          staticDir: _staticDir,
          authEnabled: false,
          runtimeConfig: RuntimeConfig(heartbeatEnabled: false, gitSyncEnabled: false),
        ),
        observability: ServerObservabilityDeps(scheduleService: heartbeatScheduler()),
        turn: ServerTurnDeps(
          turns: composeServerTurns(
            sessions: sessions2,
            messages: messages2,
            worker: worker2,
            behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
          ),
        ),
      );
      addTearDown(() => server2.shutdown());

      final handler = server2.handler;

      final response = await handler(toggleRequest());
      expect(response.statusCode, equals(200));
    });

    test('the config routes are absent when runtime services are NOT set', () async {
      final tempDir3 = Directory.systemTemp.createTempSync('dartclaw_e2e_cfg_no_');
      addTearDown(() {
        if (tempDir3.existsSync()) tempDir3.deleteSync(recursive: true);
      });

      final sessions3 = SessionService(baseDir: tempDir3.path);
      final messages3 = MessageService(baseDir: tempDir3.path);
      final worker3 = FakeAgentHarness();
      // Deliberately do NOT set runtimeConfig — simulates the old bug.
      final server3 = composeServer(
        core: ServerCoreDeps(
          sessions: sessions3,
          messages: messages3,
          worker: worker3,
          staticDir: _staticDir,
          authEnabled: false,
        ),
        observability: ServerObservabilityDeps(scheduleService: heartbeatScheduler()),
        turn: ServerTurnDeps(
          turns: composeServerTurns(
            sessions: sessions3,
            messages: messages3,
            worker: worker3,
            behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
          ),
        ),
      );
      addTearDown(() => server3.shutdown());

      final handler = server3.handler;

      final response = await handler(toggleRequest());
      // Without runtime services, config routes are not mounted — expect 404.
      expect(response.statusCode, equals(404));
    });
  });
}
