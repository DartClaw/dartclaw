import 'dart:async';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnRunner;
import 'package:dartclaw_runtime/src/turn_runner.dart'
    show CompactionCaptureStatus, CompactionObservationWriter, TurnRunner;
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnRunner;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'turn_runner_test_support.dart' show ContextReadingHarness;

TurnRunner _buildRunner({
  required AgentHarness harness,
  required MessageService messages,
  required SessionService sessions,
  required String workspaceDir,
  ContextMonitor? contextMonitor,
  CompactionObservationWriter? capture,
  EventBus? eventBus,
  String providerId = 'claude',
}) {
  return TurnRunner(
    turnLimits: const TurnLimitsConfig.defaults(),
    harness: harness,
    messages: messages,
    sessions: sessions,
    behavior: BehaviorFileService(workspaceDir: workspaceDir),
    contextMonitor: contextMonitor,
    writeCompactionObservation: capture,
    eventBus: eventBus,
    providerId: providerId,
  );
}

TurnResult _turnResult({int inputTokens = 0, int outputTokens = 0}) =>
    TurnResult(inputTokens: inputTokens, outputTokens: outputTokens);

void main() {
  late Directory tempDir;
  late String sessionsDir;
  late String workspaceDir;
  late SessionService sessions;
  late MessageService messages;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_turn_runner_compaction_test_');
    sessionsDir = p.join(tempDir.path, 'sessions');
    workspaceDir = p.join(tempDir.path, 'workspace');
    Directory(sessionsDir).createSync(recursive: true);
    Directory(workspaceDir).createSync(recursive: true);
    sessions = SessionService(baseDir: sessionsDir);
    messages = MessageService(baseDir: sessionsDir);
  });

  tearDown(() async {
    await messages.dispose();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('promotes Codex compaction bridge events onto the EventBus', () async {
    final worker = FakeAgentHarness();
    addTearDown(worker.dispose);
    final eventBus = EventBus();
    addTearDown(eventBus.dispose);
    final runner = _buildRunner(
      harness: worker,
      messages: messages,
      sessions: sessions,
      workspaceDir: workspaceDir,
      eventBus: eventBus,
      providerId: 'codex',
    );

    final startingEvents = <CompactionStartingEvent>[];
    final completedEvents = <CompactionCompletedEvent>[];
    final startingSub = eventBus.on<CompactionStartingEvent>().listen(startingEvents.add);
    final completedSub = eventBus.on<CompactionCompletedEvent>().listen(completedEvents.add);
    addTearDown(startingSub.cancel);
    addTearDown(completedSub.cancel);

    unawaited(() async {
      await worker.turnInvoked;
      worker.emit(CompactionStartingBridgeEvent());
      worker.emit(CompactionCompletedBridgeEvent());
      worker.completeSuccess(_turnResult());
    }());

    final session = await sessions.getOrCreateMainSession();
    final turnId = await runner.startTurn(session.id, [
      {'role': 'user', 'content': 'compact me'},
    ]);
    await runner.waitForOutcome(session.id, turnId);

    expect(startingEvents, hasLength(1));
    expect(startingEvents.single.sessionId, equals(session.id));
    expect(startingEvents.single.trigger, equals('auto'));
    expect(completedEvents, hasLength(1));
    expect(completedEvents.single.sessionId, equals(session.id));
    expect(completedEvents.single.trigger, equals('auto'));
    expect(completedEvents.single.preTokens, isNull);
  });

  test('Claude runners wait for their hook instead of capturing against the reserve', () async {
    final worker = ContextReadingHarness(supportsPreCompactHook: true);
    addTearDown(worker.dispose);
    final contextMonitor = ContextMonitor(reserveTokens: 20000);
    var captures = 0;
    final runner = _buildRunner(
      harness: worker,
      messages: messages,
      sessions: sessions,
      workspaceDir: workspaceDir,
      contextMonitor: contextMonitor,
      capture: (_, _, _, _, _) async {
        captures++;
        return CompactionCaptureStatus.saved;
      },
    );

    final session = await sessions.getOrCreateMainSession();
    final request = await messages.insertMessage(sessionId: session.id, role: 'user', content: 'Reserve crossed');
    unawaited(() async {
      await worker.turnInvoked;
      worker.emit(ProviderContextStartedEvent(false));
      worker.emit(ContextReadingBridgeEvent(190001, 200000));
      worker.completeSuccess(
        const TurnResult(
          inputTokens: 190001,
          outputTokens: 1,
          finalText: 'Completed',
          providerInput: ProviderTurnInput.fresh,
        ),
      );
    }());

    final turnId = await runner.startTurn(session.id, [
      {'role': 'user', 'content': request.content, admittedRequestIdKey: request.id},
    ]);
    expect((await runner.waitForOutcome(session.id, turnId)).status, TurnStatus.completed);

    expect(worker.turnCallCount, equals(1));
    expect(captures, 0);
  });
}
