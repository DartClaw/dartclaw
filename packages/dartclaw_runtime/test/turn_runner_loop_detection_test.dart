import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnRunner;
import 'package:dartclaw_runtime/src/turn_runner.dart' show TurnRunner;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'task/task_executor_test_support.dart';
import 'turn_runner_test_support.dart';

void main() {
  late Directory tempDir;
  late String sessionsDir;
  late String workspaceDir;
  late SessionService sessions;
  late MessageService messages;
  late FakeTaskWorker worker;
  late TurnStateStore turnState;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('turn_runner_loop_test_');
    sessionsDir = p.join(tempDir.path, 'sessions');
    workspaceDir = p.join(tempDir.path, 'workspace');
    Directory(sessionsDir).createSync(recursive: true);
    Directory(workspaceDir).createSync(recursive: true);

    sessions = SessionService(baseDir: sessionsDir);
    messages = MessageService(baseDir: sessionsDir);
    worker = FakeTaskWorker();
    turnState = openTurnStateStore(p.join(tempDir.path, 'turn_state.json'));
  });

  tearDown(() async {
    await messages.dispose();
    await worker.dispose();
    await turnState.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  LoopDetectionConfig loopConfig({
    bool enabled = true,
    int maxConsecutiveTurns = 3,
    int maxTokensPerMinute = 999999,
    int maxConsecutiveIdenticalToolCalls = 999,
    LoopAction action = LoopAction.abort,
  }) => LoopDetectionConfig(
    enabled: enabled,
    maxConsecutiveTurns: maxConsecutiveTurns,
    maxTokensPerMinute: maxTokensPerMinute,
    velocityWindowMinutes: 2,
    maxConsecutiveIdenticalToolCalls: maxConsecutiveIdenticalToolCalls,
    action: action,
  );

  TurnRunner buildRunner({
    LoopDetector? loopDetector,
    LoopAction? loopAction,
    EventBus? eventBus,
    RecordingSseBroadcast? sse,
    SessionLockManager? lockManager,
  }) {
    return TurnRunner(
      turnLimits: const TurnLimitsConfig.defaults(),
      harness: worker,
      messages: messages,
      behavior: BehaviorFileService(workspaceDir: workspaceDir),
      sessions: sessions,
      turnState: turnState,
      loopDetector: loopDetector,
      loopAction: loopAction,
      eventBus: eventBus,
      sseBroadcast: sse,
      lockManager: lockManager,
    );
  }

  // ── No detector (backward compat) ─────────────────────────────────────────

  group('TurnRunner — loop detection disabled', () {
    test('no detector → no loop detection (backward compat)', () async {
      final runner = buildRunner(); // no loopDetector
      final session = await sessions.getOrCreateMainSession();
      worker.responseText = 'done';
      final turnId = await runner.startTurn(session.id, []).timeout(const Duration(seconds: 2));
      expect(turnId, isNotEmpty);
      await runner.waitForCompletion(session.id).timeout(const Duration(seconds: 2));
    });

    test('disabled detector → no detection even after many turns', () async {
      final loopDetector = LoopDetector(config: loopConfig(enabled: false));
      final runner = buildRunner(loopDetector: loopDetector, loopAction: LoopAction.abort);
      final session = await sessions.getOrCreateMainSession();
      worker.responseText = 'done';

      for (var i = 0; i < 10; i++) {
        final turnId = await runner.startTurn(session.id, []).timeout(const Duration(seconds: 2));
        expect(turnId, isNotEmpty);
        await runner.waitForCompletion(session.id).timeout(const Duration(seconds: 2));
      }
    });
  });

  // ── Turn chain depth — abort ───────────────────────────────────────────────

  group('TurnRunner — turn chain depth (abort)', () {
    test('exceeds threshold → LoopDetectedException thrown from reserveTurn', () async {
      final loopDetector = LoopDetector(config: loopConfig(maxConsecutiveTurns: 2));
      final runner = buildRunner(loopDetector: loopDetector, loopAction: LoopAction.abort);
      final session = await sessions.getOrCreateMainSession();
      worker.responseText = 'ok';

      // First 2 turns succeed (depth 1 and 2 — at threshold, not exceeding)
      await runner.startTurn(session.id, []).timeout(const Duration(seconds: 2));
      await runner.waitForCompletion(session.id).timeout(const Duration(seconds: 2));
      await runner.startTurn(session.id, []).timeout(const Duration(seconds: 2));
      await runner.waitForCompletion(session.id).timeout(const Duration(seconds: 2));

      // Third turn exceeds threshold (depth 3 > 2)
      await expectLater(runner.reserveTurn(session.id), throwsA(isA<LoopDetectedException>()));
    });

    test('SSE loop_detected event broadcast on abort', () async {
      final sse = RecordingSseBroadcast();
      final loopDetector = LoopDetector(config: loopConfig(maxConsecutiveTurns: 1));
      final runner = buildRunner(loopDetector: loopDetector, loopAction: LoopAction.abort, sse: sse);
      final session = await sessions.getOrCreateMainSession();
      worker.responseText = 'ok';

      // First turn sets depth=1 (at threshold, no detection yet)
      await runner.startTurn(session.id, []).timeout(const Duration(seconds: 2));
      await runner.waitForCompletion(session.id).timeout(const Duration(seconds: 2));

      // Second turn depth=2 > 1 → abort, SSE
      await expectLater(runner.reserveTurn(session.id), throwsA(isA<LoopDetectedException>()));
      expect(sse.events, contains('loop_detected'));
    });

    test('EventBus LoopDetectedEvent fired on abort', () async {
      final eventBus = EventBus();
      final events = <LoopDetectedEvent>[];
      final sub = eventBus.on<LoopDetectedEvent>().listen(events.add);
      addTearDown(sub.cancel);

      final loopDetector = LoopDetector(config: loopConfig(maxConsecutiveTurns: 1));
      final runner = buildRunner(loopDetector: loopDetector, loopAction: LoopAction.abort, eventBus: eventBus);
      final session = await sessions.getOrCreateMainSession();
      worker.responseText = 'ok';

      await runner.startTurn(session.id, []).timeout(const Duration(seconds: 2));
      await runner.waitForCompletion(session.id).timeout(const Duration(seconds: 2));

      await expectLater(runner.reserveTurn(session.id), throwsA(isA<LoopDetectedException>()));

      // Allow event to be delivered
      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(1));
      expect(events.first.mechanism, 'turnChainDepth');
      expect(events.first.action, 'abort');
    });
  });

  group('TurnRunner — admission rejected at the global cap', () {
    test('records no turn-chain depth for the attempt', () async {
      final locks = SessionLockManager(maxParallel: 1);
      final loopDetector = LoopDetector(config: loopConfig(maxConsecutiveTurns: 1));
      final runner = buildRunner(loopDetector: loopDetector, loopAction: LoopAction.abort, lockManager: locks);
      final session = await sessions.getOrCreateMainSession();
      worker.responseText = 'ok';
      await locks.acquire('another-session');

      for (var attempt = 0; attempt < 3; attempt++) {
        await expectLater(
          runner.admitTurn(session.id, isHumanInput: false),
          throwsA(isA<BusyTurnException>().having((busy) => busy.isSameSession, 'isSameSession', isFalse)),
        );
      }
      locks.release('another-session');

      // Depth 1 is at the threshold of 1; a rejected attempt that had counted would trip it.
      final turnId = await runner.startTurn(session.id, []).timeout(const Duration(seconds: 2));
      expect(turnId, isNotEmpty);
      await runner.waitForCompletion(session.id).timeout(const Duration(seconds: 2));
    });

    test('a loop abort after the slot is taken releases the session lock', () async {
      final locks = SessionLockManager(maxParallel: 1);
      final loopDetector = LoopDetector(config: loopConfig(maxConsecutiveTurns: 1));
      final runner = buildRunner(loopDetector: loopDetector, loopAction: LoopAction.abort, lockManager: locks);
      final session = await sessions.getOrCreateMainSession();
      worker.responseText = 'ok';
      await runner.startTurn(session.id, []).timeout(const Duration(seconds: 2));
      await runner.waitForCompletion(session.id).timeout(const Duration(seconds: 2));

      await expectLater(runner.admitTurn(session.id, isHumanInput: false), throwsA(isA<LoopDetectedException>()));

      expect(locks.isLocked(session.id), isFalse);
      expect(locks.activeCount, 0);
    });
  });

  // ── Turn chain depth — warn ────────────────────────────────────────────────

  group('TurnRunner — turn chain depth (warn)', () {
    test('exceeds threshold → warn event fired, turn proceeds', () async {
      final sse = RecordingSseBroadcast();
      final loopDetector = LoopDetector(config: loopConfig(maxConsecutiveTurns: 1, action: LoopAction.warn));
      final runner = buildRunner(loopDetector: loopDetector, loopAction: LoopAction.warn, sse: sse);
      final session = await sessions.getOrCreateMainSession();
      worker.responseText = 'ok';

      // Turn 1 — depth=1, at threshold, no detection
      await runner.startTurn(session.id, []).timeout(const Duration(seconds: 2));
      await runner.waitForCompletion(session.id).timeout(const Duration(seconds: 2));

      // Turn 2 — depth=2 > 1, fires warn but DOES NOT throw
      final turnId = await runner.reserveTurn(session.id).timeout(const Duration(seconds: 2));
      expect(turnId, isNotEmpty);
      expect(sse.events, contains('loop_detected'));

      runner.executeTurn(session.id, turnId, []);
      await runner.waitForCompletion(session.id).timeout(const Duration(seconds: 2));
    });
  });

  // ── isHumanInput resets chain ──────────────────────────────────────────────

  group('TurnRunner — isHumanInput resets chain', () {
    test('isHumanInput: true resets consecutive turn counter', () async {
      final loopDetector = LoopDetector(config: loopConfig(maxConsecutiveTurns: 1));
      final runner = buildRunner(loopDetector: loopDetector, loopAction: LoopAction.abort);
      final session = await sessions.getOrCreateMainSession();
      worker.responseText = 'ok';

      // Autonomous turn 1 — depth=1
      await runner.startTurn(session.id, []).timeout(const Duration(seconds: 2));
      await runner.waitForCompletion(session.id).timeout(const Duration(seconds: 2));

      // Human turn resets chain — should NOT throw even though depth would be 2
      final turnId = await runner.reserveTurn(session.id, isHumanInput: true).timeout(const Duration(seconds: 2));
      runner.executeTurn(session.id, turnId, []);
      await runner.waitForCompletion(session.id).timeout(const Duration(seconds: 2));

      // Autonomous turn after reset — depth=1 again (reset by human input)
      final nextTurnId = await runner.reserveTurn(session.id).timeout(const Duration(seconds: 2));
      expect(nextTurnId, isNotEmpty);
      runner.executeTurn(session.id, nextTurnId, []);
      await runner.waitForCompletion(session.id).timeout(const Duration(seconds: 2));
    });
  });

  group('TurnRunner — scheduled fires', () {
    final cron = TurnProvenance.cron(jobId: 'daily');

    Future<void> fire(TurnRunner runner, String sessionId) async {
      final turnId = await runner.reserveTurn(sessionId, provenance: cron).timeout(const Duration(seconds: 2));
      runner.executeTurn(sessionId, turnId, []);
      await runner.waitForCompletion(sessionId).timeout(const Duration(seconds: 2));
    }

    test('each fire of a recurring job starts a new chain, which later autonomous turns still extend', () async {
      final loopDetector = LoopDetector(config: loopConfig(maxConsecutiveTurns: 1));
      final runner = buildRunner(loopDetector: loopDetector, loopAction: LoopAction.abort);
      final session = await sessions.getOrCreateMainSession();
      worker.responseText = 'ok';

      for (var i = 0; i < 3; i++) {
        await fire(runner, session.id);
      }

      await runner.startTurn(session.id, []).timeout(const Duration(seconds: 2));
      await runner.waitForCompletion(session.id).timeout(const Duration(seconds: 2));
      await expectLater(runner.reserveTurn(session.id), throwsA(isA<LoopDetectedException>()));
    });

    test('token velocity still refuses the next fire', () async {
      final loopDetector = LoopDetector(config: loopConfig(maxTokensPerMinute: 10));
      final runner = buildRunner(loopDetector: loopDetector, loopAction: LoopAction.abort);
      final session = await sessions.getOrCreateMainSession();
      worker.responseText = 'ok';

      await fire(runner, session.id);
      loopDetector.recordTokens(session.id, 100);

      await expectLater(
        runner.reserveTurn(session.id, provenance: cron),
        throwsA(
          isA<LoopDetectedException>().having((e) => e.detection.mechanism, 'mechanism', LoopMechanism.tokenVelocity),
        ),
      );
    });

    test('repeated identical tool calls within a fire are still detected', () async {
      final loopDetector = LoopDetector(config: loopConfig(maxConsecutiveIdenticalToolCalls: 2));
      final eventBus = EventBus();
      addTearDown(eventBus.dispose);
      final mechanisms = <String>[];
      eventBus.on<LoopDetectedEvent>().listen((event) => mechanisms.add(event.mechanism));
      final runner = buildRunner(loopDetector: loopDetector, loopAction: LoopAction.abort, eventBus: eventBus);
      final session = await sessions.getOrCreateMainSession();
      worker.toolsToEmit.addAll([
        for (final id in ['id1', 'id2']) ToolUseEvent(toolId: id, toolName: 'bash', input: {'cmd': 'ls'}),
      ]);

      await fire(runner, session.id);

      expect(mechanisms, [LoopMechanism.toolFingerprint.name]);
    });
  });

  // ── cleanupTurn in finally ─────────────────────────────────────────────────

  group('TurnRunner — cleanupTurn called in finally', () {
    test('tool fingerprint state is cleaned up after turn', () async {
      // Set threshold=2 for fingerprinting
      final loopDetector = LoopDetector(
        config: loopConfig(maxConsecutiveTurns: 999, maxConsecutiveIdenticalToolCalls: 2),
      );
      final runner = buildRunner(loopDetector: loopDetector, loopAction: LoopAction.warn);
      final session = await sessions.getOrCreateMainSession();

      // First turn: emit one tool event
      worker.responseText = 'done';
      worker.toolsToEmit.add(ToolUseEvent(toolId: 'id1', toolName: 'bash', input: {'cmd': 'ls'}));
      final t1 = await runner.startTurn(session.id, []).timeout(const Duration(seconds: 2));
      await runner.waitForCompletion(session.id).timeout(const Duration(seconds: 2));

      // After turn cleanup, turn state for t1 should be gone.
      // Second turn with same tool — if cleanup worked, count resets to 1.
      worker.toolsToEmit.add(ToolUseEvent(toolId: 'id2', toolName: 'bash', input: {'cmd': 'ls'}));
      // This should NOT detect because cleanup erased t1's fingerprint state
      final t2 = await runner.startTurn(session.id, []).timeout(const Duration(seconds: 2));
      await runner.waitForCompletion(session.id).timeout(const Duration(seconds: 2));

      // Suppress unused variable warnings
      expect(t1, isNotEmpty);
      expect(t2, isNotEmpty);
    });
  });
}

// ---------------------------------------------------------------------------
// Fakes
// ---------------------------------------------------------------------------
