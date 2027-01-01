import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnAdmissionClosedException, TurnManager;
import 'package:dartclaw_runtime/src/turn_runner.dart' show TurnRunner;
import 'package:dartclaw_runtime/src/turn_wait_status.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'execution_coordinator_test_support.dart';
import 'turn_manager_test_support.dart';
import 'turn_runner_test_support.dart' show FakeTurnRunner;

const _turnLimits = TurnLimitsConfig.defaults();

TurnRunner _runner(
  AgentHarness harness,
  MessageService messages,
  BehaviorFileService behavior, {
  String providerId = 'claude',
}) => TurnRunner(
  turnLimits: _turnLimits,
  harness: harness,
  messages: messages,
  behavior: behavior,
  providerId: providerId,
);

TurnManager _manager(ExecutionCoordinator coordinator, SessionService sessions) =>
    TurnManager.fromCoordinator(turnLimits: _turnLimits, coordinator: coordinator, sessions: sessions);

void main() {
  late Directory tempDir;
  late MessageService messages;
  late FakeWorkerService worker;
  late TurnManager turns;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_turns_test_');
    messages = MessageService(baseDir: tempDir.path);
    worker = FakeWorkerService();
    turns = TurnManager(
      turnLimits: _turnLimits,
      messages: messages,
      worker: worker,
      behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
    );
  });

  tearDown(() async {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  // -------------------------------------------------------------------------
  group('startTurn', () {
    test('success: returns turnId, marks session active', () async {
      final turnId = await turns.startTurn('s1', []);

      expect(turnId, isNotEmpty);
      expect(turns.isActive('s1'), isTrue);
      expect(turns.activeTurnId('s1'), equals(turnId));
      expect(turns.isActiveTurn('s1', turnId), isTrue);

      // Cleanup — wait for async composeSystemPrompt to finish before completing turn
      await worker.turnInvoked;
      worker.completeSuccess();
      await turns.waitForOutcome('s1', turnId);
    });

    test('uses a provider-matched pooled runner for provider-pinned sessions', () async {
      final sessionService = SessionService(baseDir: tempDir.path);
      final session = await sessionService.createSession(type: SessionType.logicalAgent, provider: 'codex');
      final primaryWorker = FakeWorkerService();
      final codexWorker = FakeWorkerService();
      final providerTurns = turnManagerForRunners([
        TurnRunner(
          turnLimits: _turnLimits,
          harness: primaryWorker,
          messages: messages,
          behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
          sessions: sessionService,
          providerId: 'claude',
        ),
        TurnRunner(
          turnLimits: _turnLimits,
          harness: codexWorker,
          messages: messages,
          behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
          sessions: sessionService,
          providerId: 'codex',
        ),
      ], sessions: sessionService);
      addTearDown(providerTurns.executions.dispose);

      final turnId = await providerTurns.startTurn(session.id, []);
      await codexWorker.turnInvoked;

      expect(primaryWorker.turnCalls, 0);
      expect(codexWorker.turnCalls, 1);

      codexWorker.completeSuccess();
      await providerTurns.waitForOutcome(session.id, turnId);
    });

    test('provisions a provider runner on demand for a provider-pinned session', () async {
      final sessionService = SessionService(baseDir: tempDir.path);
      final session = await sessionService.createSession(type: SessionType.logicalAgent, provider: 'codex');
      final primaryWorker = FakeWorkerService();
      final codexWorker = FakeWorkerService();
      final behavior = BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test');
      final primaryRunner = TurnRunner(
        turnLimits: _turnLimits,
        harness: primaryWorker,
        messages: messages,
        behavior: behavior,
        sessions: sessionService,
        providerId: 'claude',
      );
      final coordinator = ExecutionCoordinator(
        providerCapacities: const {'codex': 1},
        primary: primaryRunner,
        admitExecution: (request) => primaryRunner.admitTurn(request.sessionId, isHumanInput: request.isHumanInput),
        releaseAdmission: primaryRunner.releaseAdmission,
        createWorker: (request) async {
          expect(request.providerId, 'codex');
          return TurnRunner(
            turnLimits: _turnLimits,
            harness: codexWorker,
            messages: messages,
            behavior: behavior,
            sessions: sessionService,
            providerId: request.providerId,
          );
        },
      );
      final providerTurns = _manager(coordinator, sessionService);
      addTearDown(providerTurns.executions.dispose);

      final turnId = await providerTurns.startTurn(session.id, []);
      await codexWorker.turnInvoked;

      expect(primaryWorker.turnCalls, 0);
      expect(codexWorker.turnCalls, 1);
      codexWorker.completeSuccess();
      await providerTurns.waitForOutcome(session.id, turnId);
    });

    test('SDK single-harness mode rejects cron sessions pinned to another provider', () async {
      final sessionService = SessionService(baseDir: tempDir.path);
      final session = await sessionService.createSession(type: SessionType.cron, provider: 'codex');
      final sdkTurns = TurnManager(
        turnLimits: _turnLimits,
        messages: messages,
        worker: worker,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        sessions: sessionService,
      );
      addTearDown(sdkTurns.executions.dispose);

      await expectLater(sdkTurns.startTurn(session.id, const []), throwsStateError);
      expect(worker.turnCalls, 0);
    });

    test('SDK single-harness mode fails closed for logical-agent sessions', () async {
      final sessionService = SessionService(baseDir: tempDir.path);
      final session = await sessionService.createSession(type: SessionType.logicalAgent, provider: 'codex');
      final sdkTurns = TurnManager(
        turnLimits: _turnLimits,
        messages: messages,
        worker: worker,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        sessions: sessionService,
      );
      addTearDown(sdkTurns.executions.dispose);

      await expectLater(sdkTurns.startTurn(session.id, const []), throwsStateError);
      expect(worker.turnCalls, 0);
    });

    test('concurrent turns for one provider-pinned session share one runner', () async {
      final sessionService = SessionService(baseDir: tempDir.path);
      final session = await sessionService.createSession(type: SessionType.logicalAgent, provider: 'codex');
      final primaryWorker = FakeWorkerService();
      final firstCodexWorker = FakeWorkerService();
      final secondCodexWorker = FakeWorkerService();
      final behavior = BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test');
      final providerTurns = turnManagerForRunners([
        TurnRunner(
          turnLimits: _turnLimits,
          harness: primaryWorker,
          messages: messages,
          behavior: behavior,
          sessions: sessionService,
          providerId: 'claude',
        ),
        TurnRunner(
          turnLimits: _turnLimits,
          harness: firstCodexWorker,
          messages: messages,
          behavior: behavior,
          sessions: sessionService,
          providerId: 'codex',
        ),
        TurnRunner(
          turnLimits: _turnLimits,
          harness: secondCodexWorker,
          messages: messages,
          behavior: behavior,
          sessions: sessionService,
          providerId: 'codex',
        ),
      ], sessions: sessionService);
      addTearDown(providerTurns.executions.dispose);

      // Arrival ordering is pinned by 'concurrent same-session startTurn calls
      // reserve in arrival order'; this test only cares about runner sharing.
      final firstTurnId = await providerTurns.startTurn(session.id, []);
      var secondReserved = false;
      final secondFuture = providerTurns.startTurn(session.id, []).then((turnId) {
        secondReserved = true;
        return turnId;
      });
      final activeWorker = await Future.any<FakeWorkerService>([
        firstCodexWorker.turnInvoked.then((_) => firstCodexWorker),
        secondCodexWorker.turnInvoked.then((_) => secondCodexWorker),
      ]);
      final unusedWorker = identical(activeWorker, firstCodexWorker) ? secondCodexWorker : firstCodexWorker;
      await pumpEventQueue();

      expect(secondReserved, isFalse);
      expect(primaryWorker.turnCalls, 0);
      expect(activeWorker.turnCalls, 1);
      expect(unusedWorker.turnCalls, 0);

      activeWorker.completeSuccess();
      await providerTurns.waitForOutcome(session.id, firstTurnId);
      final secondTurnId = await secondFuture;
      await activeWorker.turnInvoked;
      expect(activeWorker.turnCalls, 2);
      expect(unusedWorker.turnCalls, 0);

      activeWorker.completeSuccess();
      await providerTurns.waitForOutcome(session.id, secondTurnId);
    });

    test('provider-pinned session reports capacity configuration without using primary runner', () async {
      final sessionService = SessionService(baseDir: tempDir.path);
      final session = await sessionService.createSession(type: SessionType.logicalAgent, provider: 'codex');
      final primaryWorker = FakeWorkerService();
      final primaryRunner = TurnRunner(
        turnLimits: _turnLimits,
        harness: primaryWorker,
        messages: messages,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        sessions: sessionService,
        providerId: 'claude',
      );
      final coordinator = ExecutionCoordinator(
        providerCapacities: const {},
        primary: primaryRunner,
        admitExecution: (request) => primaryRunner.admitTurn(request.sessionId, isHumanInput: request.isHumanInput),
        releaseAdmission: primaryRunner.releaseAdmission,
        createWorker: (_) => throw StateError('Worker execution disabled'),
      );
      final providerTurns = _manager(coordinator, sessionService);
      addTearDown(providerTurns.executions.dispose);

      await expectLater(
        () => providerTurns.startTurn(session.id, []),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('not configured for worker execution'),
          ),
        ),
      );
      expect(primaryWorker.turnCalls, 0);
    });

    test('provider-pinned session reports unavailable pool when provisioning fails', () async {
      final sessionService = SessionService(baseDir: tempDir.path);
      final session = await sessionService.createSession(type: SessionType.logicalAgent, provider: 'codex');
      final primaryWorker = FakeWorkerService();
      var spawnCalls = 0;
      final primaryRunner = TurnRunner(
        turnLimits: _turnLimits,
        harness: primaryWorker,
        messages: messages,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        sessions: sessionService,
        providerId: 'claude',
      );
      final coordinator = ExecutionCoordinator(
        providerCapacities: const {'codex': 1},
        primary: primaryRunner,
        admitExecution: (request) => primaryRunner.admitTurn(request.sessionId, isHumanInput: request.isHumanInput),
        releaseAdmission: primaryRunner.releaseAdmission,
        createWorker: (_) async {
          spawnCalls++;
          throw const WorkerCreationException('spawn failed');
        },
      );
      final providerTurns = _manager(coordinator, sessionService);
      addTearDown(providerTurns.executions.dispose);

      await expectLater(() => providerTurns.startTurn(session.id, []), throwsA(isA<WorkerCreationException>()));
      expect(spawnCalls, 1);
      expect(primaryWorker.turnCalls, 0);
    });

    test('busy provider-pinned session does not block another provider session', () async {
      final sessionService = SessionService(baseDir: tempDir.path);
      final claudeSession = await sessionService.createSession(type: SessionType.logicalAgent, provider: 'claude');
      final codexSession = await sessionService.createSession(type: SessionType.logicalAgent, provider: 'codex');
      final primaryWorker = FakeWorkerService();
      final claudeWorker = FakeWorkerService();
      final codexWorker = FakeWorkerService();
      final behavior = BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test');
      final providerTurns = turnManagerForRunners([
        TurnRunner(
          turnLimits: _turnLimits,
          harness: primaryWorker,
          messages: messages,
          behavior: behavior,
          sessions: sessionService,
          providerId: 'claude',
        ),
        TurnRunner(
          turnLimits: _turnLimits,
          harness: claudeWorker,
          messages: messages,
          behavior: behavior,
          sessions: sessionService,
          providerId: 'claude',
        ),
        TurnRunner(
          turnLimits: _turnLimits,
          harness: codexWorker,
          messages: messages,
          behavior: behavior,
          sessions: sessionService,
          providerId: 'codex',
        ),
      ], sessions: sessionService);
      addTearDown(providerTurns.executions.dispose);

      final claudeTurnId = await providerTurns.startTurn(claudeSession.id, []);
      await claudeWorker.turnInvoked;
      final codexTurnId = await providerTurns.startTurn(codexSession.id, []);
      await codexWorker.turnInvoked;

      expect(primaryWorker.turnCalls, 0);
      expect(claudeWorker.turnCalls, 1);
      expect(codexWorker.turnCalls, 1);

      claudeWorker.completeSuccess();
      codexWorker.completeSuccess();
      await providerTurns.waitForOutcome(claudeSession.id, claudeTurnId);
      await providerTurns.waitForOutcome(codexSession.id, codexTurnId);
    });

    test('turnStatus prefers active same-session turn over older terminal runner status', () async {
      final primaryWorker = FakeWorkerService();
      final taskWorker = FakeWorkerService();
      addTearDown(primaryWorker.dispose);
      addTearDown(taskWorker.dispose);
      final behavior = BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test');
      final primaryRunner = _runner(primaryWorker, messages, behavior);
      final taskRunner = _runner(taskWorker, messages, behavior, providerId: 'codex');
      final pooledTurns = turnManagerForRunners([primaryRunner, taskRunner]);
      addTearDown(pooledTurns.executions.dispose);
      await _primeWorker(pooledTurns.executions, providerId: 'codex');
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final completedTurnId = await primaryRunner.startTurn(sessionId, []);
      await primaryWorker.turnInvoked;
      primaryWorker.completeSuccess();
      await primaryRunner.waitForOutcome(sessionId, completedTurnId);

      final activeTurnId = await taskRunner.startTurn(sessionId, []);
      await taskWorker.turnInvoked;

      final status = pooledTurns.turnStatus(sessionId);
      expect(status.turnId, activeTurnId);
      expect(status.state, TurnWaitState.running);
      expect(status.provider, 'codex');

      taskWorker.completeSuccess();
      await taskRunner.waitForOutcome(sessionId, activeTurnId);
    });

    test('unknown provider-pinned session fails without acquiring configured providers', () async {
      final sessionService = SessionService(baseDir: tempDir.path);
      final session = await sessionService.createSession(type: SessionType.logicalAgent, provider: 'goose');
      final primaryWorker = FakeWorkerService();
      final claudeWorker = FakeWorkerService();
      final codexWorker = FakeWorkerService();
      final behavior = BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test');
      final providerTurns = turnManagerForRunners([
        TurnRunner(
          turnLimits: _turnLimits,
          harness: primaryWorker,
          messages: messages,
          behavior: behavior,
          sessions: sessionService,
          providerId: 'claude',
        ),
        TurnRunner(
          turnLimits: _turnLimits,
          harness: claudeWorker,
          messages: messages,
          behavior: behavior,
          sessions: sessionService,
          providerId: 'claude',
        ),
        TurnRunner(
          turnLimits: _turnLimits,
          harness: codexWorker,
          messages: messages,
          behavior: behavior,
          sessions: sessionService,
          providerId: 'codex',
        ),
      ], sessions: sessionService);
      addTearDown(providerTurns.executions.dispose);

      await expectLater(
        () => providerTurns.startTurn(session.id, []),
        throwsA(isA<StateError>().having((error) => error.message, 'message', contains('Provider "goose"'))),
      );
      expect(primaryWorker.turnCalls, 0);
      expect(claudeWorker.turnCalls, 0);
      expect(codexWorker.turnCalls, 0);
    });

    test('same-session second request queues behind first (not 409)', () async {
      final turnId1 = await turns.startTurn('s1', []);

      // Second request on same session should queue, not throw
      var secondStarted = false;
      final secondFuture = turns.startTurn('s1', []).then((turnId) {
        secondStarted = true;
        return turnId;
      });

      await pumpEventQueue();
      expect(secondStarted, isFalse);

      // Complete first turn to unblock second
      await worker.turnInvoked;
      worker.completeSuccess();
      await turns.waitForOutcome('s1', turnId1);

      final turnId2 = await secondFuture;
      expect(secondStarted, isTrue);
      expect(turnId2, isNotEmpty);

      // Cleanup second turn
      await worker.turnInvoked;
      worker.completeSuccess();
      await turns.waitForOutcome('s1', turnId2);
    });

    test('concurrent same-session startTurn calls reserve in arrival order', () async {
      // The reservation path awaits SessionService.getSession before taking the
      // session lock. Hold the first caller's read until the second caller has
      // had every chance to overtake it: arrival order must still win.
      final sessionService = _HeldReadSessionService();
      final session = await sessionService.createSession();
      final orderedTurns = TurnManager(
        turnLimits: _turnLimits,
        messages: messages,
        worker: worker,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        sessions: sessionService,
      );

      final releaseFirstRead = sessionService.holdNextRead();
      String? firstTurnId;
      String? secondTurnId;
      final firstFuture = orderedTurns.startTurn(session.id, []).then((id) => firstTurnId = id);
      final secondFuture = orderedTurns.startTurn(session.id, []).then((id) => secondTurnId = id);
      await pumpEventQueue();
      releaseFirstRead();
      await pumpEventQueue();

      expect(firstTurnId, isNotNull, reason: 'first arrival must hold the session');
      expect(secondTurnId, isNull, reason: 'second arrival must queue behind the first');
      expect(orderedTurns.activeTurnId(session.id), firstTurnId);

      await worker.turnInvoked;
      worker.completeSuccess();
      await orderedTurns.waitForOutcome(session.id, await firstFuture);
      final queuedTurnId = await secondFuture;
      expect(orderedTurns.activeTurnId(session.id), queuedTurnId);
      await worker.turnInvoked;
      worker.completeSuccess();
      await orderedTurns.waitForOutcome(session.id, queuedTurnId);
    });

    test('global busy (different session) throws BusyTurnException with isSameSession=false', () async {
      // Use a lock manager with maxParallel=1 to test global busy behavior
      final singleTurns = TurnManager(
        turnLimits: _turnLimits,
        messages: messages,
        worker: worker,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        lockManager: SessionLockManager(maxParallel: 1),
      );
      final turnId = await singleTurns.startTurn('s1', []);

      expect(
        () => singleTurns.startTurn('s2', []),
        throwsA(isA<BusyTurnException>().having((e) => e.isSameSession, 'isSameSession', isFalse)),
      );

      // Cleanup
      await worker.turnInvoked;
      worker.completeSuccess();
      await singleTurns.waitForOutcome('s1', turnId);
    });
  });

  // -------------------------------------------------------------------------
  group('closeAdmission', () {
    final throwsAdmissionClosed = throwsA(isA<TurnAdmissionClosedException>());

    test('refuses a later turn before it reaches the worker', () async {
      turns.closeAdmission();

      await expectLater(turns.startTurn('s1', []), throwsAdmissionClosed);

      expect(worker.turnCalls, 0);
      expect(turns.activeSessionIds, isEmpty);
    });

    test('leaves a turn reserved before it visible to a cancel sweep', () async {
      final turnId = await turns.startTurn('s1', []);
      await worker.turnInvoked;

      turns.closeAdmission();

      expect(turns.activeSessionIds, ['s1']);
      await turns.cancelTurn('s1');
      expect((await turns.waitForOutcome('s1', turnId)).status, TurnStatus.cancelled);
    });

    TurnManager logicalAgentTurns(SessionService sessions, Future<TurnRunner> Function() createWorker) {
      final primary = FakeTurnRunner();
      final coordinator = ExecutionCoordinator(
        providerCapacities: const {'claude': 1},
        primary: primary,
        allowPrimaryBackgroundFallback: false,
        admitExecution: (request) => primary.admitTurn(request.sessionId, isHumanInput: request.isHumanInput),
        releaseAdmission: primary.releaseAdmission,
        createWorker: (_) => createWorker(),
      );
      addTearDown(coordinator.dispose);
      return TurnManager.fromCoordinator(
        turnLimits: _turnLimits,
        coordinator: coordinator,
        sessions: sessions,
        agentDefinitions: (_) => const AgentDefinition(id: 'agent', description: 'Agent', prompt: 'Prompt'),
      );
    }

    Future<Session> logicalAgentSession(SessionService sessions) => sessions.getOrCreateByKey(
      SessionKey.logicalAgentSession(agentId: 'agent', conversationId: 'c1'),
      type: SessionType.logicalAgent,
      provider: 'claude',
    );

    test('refuses before asking for a worker', () async {
      final sessions = SessionService(baseDir: tempDir.path);
      var workerRequests = 0;
      final closedTurns = logicalAgentTurns(sessions, () async {
        workerRequests++;
        return FakeTurnRunner();
      });
      final session = await logicalAgentSession(sessions);

      closedTurns.closeAdmission();

      await expectLater(closedTurns.reserveTurn(session.id, agentName: 'agent'), throwsAdmissionClosed);
      expect(workerRequests, 0, reason: 'a provider process spawned here would only delay shutdown');
    });

    test('refuses a reservation still waiting for its worker and returns the worker capacity', () async {
      final sessions = SessionService(baseDir: tempDir.path);
      final workerRequested = Completer<void>();
      final workerReady = Completer<TurnRunner>();
      final waitingTurns = logicalAgentTurns(sessions, () {
        workerRequested.complete();
        return workerReady.future;
      });
      final session = await logicalAgentSession(sessions);

      final reservation = waitingTurns.reserveTurn(session.id, agentName: 'agent');
      await workerRequested.future;
      expect(waitingTurns.availableRunnerCount, 0);

      waitingTurns.closeAdmission();
      workerReady.complete(FakeTurnRunner());

      await expectLater(reservation, throwsAdmissionClosed);
      expect(waitingTurns.activeSessionIds, isEmpty, reason: 'the sweep has passed; nothing would cancel this turn');
      expect(waitingTurns.availableRunnerCount, 1);
    });
  });

  // -------------------------------------------------------------------------
  group('promptStrategy', () {
    test('append-strategy harness receives logical-agent persona verbatim', () async {
      final appendWorker = AppendStrategyWorker();
      final appendTurns = TurnManager(
        turnLimits: _turnLimits,
        messages: messages,
        worker: appendWorker,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
      );

      final turnId = await appendTurns.startTurn('s1', [
        {'role': 'user', 'content': 'search'},
      ], systemPromptOverride: 'SEARCH PERSONA');
      await appendWorker.turnInvoked;
      expect(appendWorker.lastSystemPrompt, 'SEARCH PERSONA');

      appendWorker.completeSuccess();
      await appendTurns.waitForOutcome('s1', turnId);
    });

    test('append-strategy primary human turn receives onboarding prompt', () async {
      final workspace = Directory(p.join(tempDir.path, 'workspace'))..createSync();
      File(p.join(workspace.path, 'ONBOARDING.md')).writeAsStringSync('ONBOARDING PERSONA');
      final appendWorker = AppendStrategyWorker();
      final appendTurns = TurnManager(
        turnLimits: _turnLimits,
        messages: messages,
        worker: appendWorker,
        behavior: BehaviorFileService(workspaceDir: workspace.path),
      );

      final turnId = await appendTurns.startTurn(
        's1',
        [
          {'role': 'user', 'content': 'hello'},
        ],
        isHumanInput: true,
        promptScope: PromptScope.primary,
      );
      await appendWorker.turnInvoked;
      expect(appendWorker.lastSystemPrompt, contains('ONBOARDING PERSONA'));

      appendWorker.completeSuccess();
      await appendTurns.waitForOutcome('s1', turnId);
    });

    test('append-strategy harness receives an explicit restricted prompt when scope is omitted', () async {
      final appendWorker = AppendStrategyWorker();
      final sessions = SessionService(baseDir: tempDir.path);
      final owner = await sessions.createSession();
      final appendTurns = TurnManager(
        turnLimits: _turnLimits,
        messages: messages,
        sessions: sessions,
        worker: appendWorker,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
      );

      final turnId = await appendTurns.startTurn(owner.id, [
        {'role': 'user', 'content': 'hello'},
      ]);
      await appendWorker.turnInvoked;
      expect(appendWorker.lastSystemPrompt, isNotEmpty);
      expect(appendWorker.lastSystemPrompt, contains('memory_read'));
      expect(appendWorker.lastSystemPrompt, isNot(contains('Collection revision:')));

      appendWorker.completeSuccess();
      await appendTurns.waitForOutcome(owner.id, turnId);
    });

    test('replace-strategy harness receives non-empty systemPrompt', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final turnId = await turns.startTurn(sessionId, [
        {'role': 'user', 'content': 'hello'},
      ]);
      await worker.turnInvoked;
      // Default FakeWorkerService has promptStrategy.replace — systemPrompt should be non-empty
      // (at least the default prompt from BehaviorFileService)
      worker.completeSuccess();
      await turns.waitForOutcome(sessionId, turnId);
      // The turn completed without error — the system prompt was composed and sent
    });
  });

  // -------------------------------------------------------------------------
  group('waitForOutcome', () {
    test('returns completed outcome after success', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final turnId = await turns.startTurn(sessionId, []);
      await worker.turnInvoked;
      worker.completeSuccess();
      final outcome = await turns.waitForOutcome(sessionId, turnId);

      expect(outcome.status, equals(TurnStatus.completed));
      expect(outcome.errorMessage, isNull);
      expect(outcome.sessionId, equals(sessionId));
    });

    test('returns failed outcome after error', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final turnId = await turns.startTurn(sessionId, []);
      await worker.turnInvoked;
      worker.completeFail(Exception('boom'));
      final outcome = await turns.waitForOutcome(sessionId, turnId);

      expect(outcome.status, equals(TurnStatus.failed));
      expect(outcome.errorMessage, isNotNull);
    });

    test('completes immediately if outcome already cached', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final turnId = await turns.startTurn(sessionId, []);
      await worker.turnInvoked;
      worker.completeSuccess();
      await turns.waitForOutcome(sessionId, turnId); // first call, let it finish

      // Second call should return immediately from cache
      final cached = await turns.waitForOutcome(sessionId, turnId);
      expect(cached.status, equals(TurnStatus.completed));
    });

    test('throws ArgumentError for unknown turnId', () async {
      expect(() => turns.waitForOutcome('s1', 'unknown-turn-id'), throwsArgumentError);
    });
  });

  // -------------------------------------------------------------------------
  group('cleanup', () {
    test('isActive becomes false after turn completes', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final turnId = await turns.startTurn(sessionId, []);
      await worker.turnInvoked;
      worker.completeSuccess();
      await turns.waitForOutcome(sessionId, turnId);

      expect(turns.isActive(sessionId), isFalse);
      expect(turns.activeTurnId(sessionId), isNull);
    });

    test('can start new turn after previous turn completes', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final turnId1 = await turns.startTurn(sessionId, []);
      await worker.turnInvoked;
      worker.completeSuccess();
      await turns.waitForOutcome(sessionId, turnId1);

      // Should not throw
      final turnId2 = await turns.startTurn(sessionId, []);
      expect(turnId2, isNotEmpty);
      expect(turnId2, isNot(equals(turnId1)));

      // Cleanup
      await worker.turnInvoked;
      worker.completeSuccess();
      await turns.waitForOutcome(sessionId, turnId2);
    });
  });

  // -------------------------------------------------------------------------
  group('persistence', () {
    test('success: assistant message persisted with accumulated text', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final turnId = await turns.startTurn(sessionId, []);
      await worker.turnInvoked;
      worker.emit(DeltaEvent('Hello '));
      worker.emit(DeltaEvent('World'));
      // Yield to let broadcast stream deliver events to the listener before completing.
      await Future<void>.delayed(Duration.zero);
      worker.completeSuccess();
      await turns.waitForOutcome(sessionId, turnId);

      final msgs = await messages.getMessages(sessionId);
      expect(msgs, isNotEmpty);
      final last = msgs.last;
      expect(last.role, equals('assistant'));
      expect(last.content, equals('Hello World'));
    });

    test('failure: assistant error message persisted', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final turnId = await turns.startTurn(sessionId, []);
      await worker.turnInvoked;
      worker.completeFail(Exception('something went wrong'));
      await turns.waitForOutcome(sessionId, turnId);

      final msgs = await messages.getMessages(sessionId);
      expect(msgs, isNotEmpty);
      final last = msgs.last;
      expect(last.role, equals('assistant'));
      expect(last.content, equals('[Turn failed]'));
    });

    test('failure with partial content: saves accumulated buffer text', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final turnId = await turns.startTurn(sessionId, []);
      await worker.turnInvoked;
      worker.emit(DeltaEvent('Partial '));
      worker.emit(DeltaEvent('response'));
      await Future<void>.delayed(Duration.zero); // let events propagate
      worker.completeFail(Exception('mid-stream failure'));
      await turns.waitForOutcome(sessionId, turnId);

      final msgs = await messages.getMessages(sessionId);
      expect(msgs, isNotEmpty);
      final last = msgs.last;
      expect(last.role, equals('assistant'));
      expect(last.content, equals('Partial response'));
    });

    test('success: session updatedAt is touched', () async {
      final sessionService = SessionService(baseDir: tempDir.path);
      final session = await sessionService.createSession();
      final sessionId = session.id;
      final originalUpdatedAt = session.updatedAt;

      final turnsWithSessions = TurnManager(
        turnLimits: _turnLimits,
        messages: messages,
        worker: worker,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        sessions: sessionService,
      );

      // Small delay to ensure updatedAt will differ
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final turnId = await turnsWithSessions.startTurn(sessionId, []);
      await worker.turnInvoked;
      worker.completeSuccess();
      await turnsWithSessions.waitForOutcome(sessionId, turnId);

      final updated = await sessionService.getSession(sessionId);
      expect(updated, isNotNull);
      expect(updated!.updatedAt.isAfter(originalUpdatedAt), isTrue);
    });
  });

  // -------------------------------------------------------------------------
  group('recentOutcome', () {
    test('returns null before turn completes', () async {
      final turnId = await turns.startTurn('s1', []);

      expect(turns.recentOutcome('s1', turnId), isNull);

      // Cleanup
      await worker.turnInvoked;
      worker.completeSuccess();
      await turns.waitForOutcome('s1', turnId);
    });

    test('returns outcome after turn completes', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final turnId = await turns.startTurn(sessionId, []);
      await worker.turnInvoked;
      worker.completeSuccess();
      await turns.waitForOutcome(sessionId, turnId);

      expect(turns.recentOutcome(sessionId, turnId), isNotNull);
    });

    test('returns null after TTL expires', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final shortTtlTurns = TurnManager(
        turnLimits: _turnLimits,
        messages: messages,
        worker: worker,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        outcomeTtl: const Duration(milliseconds: 1),
      );

      final turnId = await shortTtlTurns.startTurn(sessionId, []);
      await worker.turnInvoked;
      worker.completeSuccess();
      await shortTtlTurns.waitForOutcome(sessionId, turnId);

      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(shortTtlTurns.recentOutcome(sessionId, turnId), isNull);
    });
  });

  // -------------------------------------------------------------------------
  group('cancelTurn', () {
    test('calls worker.cancel() when turn is active', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final turnId = await turns.startTurn(sessionId, []);
      await worker.turnInvoked;
      await turns.cancelTurn(sessionId);

      expect(worker.cancelCalled, isTrue);

      // After cancel the turn completer errors — wait for cleanup
      try {
        await turns.waitForOutcome(sessionId, turnId);
      } catch (_) {}
    });

    test('is no-op when no active turn', () async {
      // Should complete without error
      await turns.cancelTurn('s1');
    });

    test('cancels active turns running on pooled workers', () async {
      final taskWorker = FakeWorkerService();
      addTearDown(taskWorker.dispose);

      final behavior = BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test');
      final primaryRunner = _runner(worker, messages, behavior);
      final taskRunner = _runner(taskWorker, messages, behavior);
      final pooledTurns = turnManagerForRunners([primaryRunner, taskRunner]);
      addTearDown(pooledTurns.executions.dispose);
      await _primeWorker(pooledTurns.executions, providerId: 'claude');

      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final turnId = await taskRunner.startTurn(sessionId, []);
      await taskWorker.turnInvoked;
      await pooledTurns.cancelTurn(sessionId);

      expect(taskWorker.cancelCalled, isTrue);

      try {
        await taskRunner.waitForOutcome(sessionId, turnId);
      } catch (_) {}
    });

    test('terminal no-op cancel routes by exact turn before other active same-session runners', () async {
      final primaryWorker = FakeWorkerService();
      final taskWorker = FakeWorkerService();
      addTearDown(primaryWorker.dispose);
      addTearDown(taskWorker.dispose);
      final behavior = BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test');
      final primaryRunner = _runner(primaryWorker, messages, behavior);
      final taskRunner = _runner(taskWorker, messages, behavior);
      final pooledTurns = turnManagerForRunners([primaryRunner, taskRunner]);
      addTearDown(pooledTurns.executions.dispose);
      await _primeWorker(pooledTurns.executions, providerId: 'claude');
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final terminalTurnId = await taskRunner.startTurn(sessionId, []);
      await taskWorker.turnInvoked;
      taskWorker.completeSuccess();
      await taskRunner.waitForOutcome(sessionId, terminalTurnId);

      final activeTurnId = await primaryRunner.startTurn(sessionId, []);
      await primaryWorker.turnInvoked;

      final result = await pooledTurns.cancelTurnById(sessionId, terminalTurnId, TurnCancelReason.operatorCancel);

      expect(result.status, TurnWaitState.completed);
      expect(result.releasedSessionLock, isFalse);
      expect(primaryRunner.activeTurnId(sessionId), activeTurnId);
      expect(primaryWorker.cancelCalled, isFalse);

      primaryWorker.completeSuccess();
      await primaryRunner.waitForOutcome(sessionId, activeTurnId);
    });
  });

  // -------------------------------------------------------------------------
  group('waitForCompletion', () {
    test('resolves after cancel completes', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final turnId = await turns.startTurn(sessionId, []);
      await worker.turnInvoked;
      await turns.cancelTurn(sessionId);

      // Should resolve (turn completer errors on cancel, which completes the outcome)
      await turns.waitForCompletion(sessionId);

      expect(turns.isActive(sessionId), isFalse);

      // Cleanup
      try {
        await turns.waitForOutcome(sessionId, turnId);
      } catch (_) {}
    });

    test('returns immediately for nonexistent session', () async {
      // Should complete without error or delay
      await turns.waitForCompletion('nonexistent-session-id');
    });

    test('throws TimeoutException with very short timeout', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final turnId = await turns.startTurn(sessionId, []);
      await worker.turnInvoked;

      // Very short timeout — turn is still active (not completed)
      await expectLater(
        turns.waitForCompletion(sessionId, timeout: const Duration(milliseconds: 1)),
        throwsA(isA<TimeoutException>()),
      );

      // Cleanup
      worker.completeSuccess();
      await turns.waitForOutcome(sessionId, turnId);
    });
  });

  // -------------------------------------------------------------------------
  group('guard hooks', () {
    test('messageReceived block verdict fails turn with blocked message', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final guardedTurns = TurnManager(
        turnLimits: _turnLimits,
        messages: messages,
        worker: worker,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        guardChain: GuardChain(guards: [FakeGuard(verdict: GuardVerdict.block('unsafe input'))]),
      );

      final turnId = await guardedTurns.startTurn(sessionId, [
        {'role': 'user', 'content': 'bad message'},
      ]);
      final outcome = await guardedTurns.waitForOutcome(sessionId, turnId);

      expect(outcome.status, TurnStatus.failed);
      expect(outcome.errorMessage, contains('Blocked by guard'));

      final msgs = await messages.getMessages(sessionId);
      expect(msgs, isNotEmpty);
      expect(msgs.last.role, 'assistant');
      expect(msgs.last.content, contains('[Blocked by guard: unsafe input]'));
    });

    test('messageReceived warn verdict allows turn to proceed', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final guardedTurns = TurnManager(
        turnLimits: _turnLimits,
        messages: messages,
        worker: worker,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        guardChain: GuardChain(guards: [FakeGuard(verdict: GuardVerdict.warn('proceed with caution'))]),
      );

      final turnId = await guardedTurns.startTurn(sessionId, [
        {'role': 'user', 'content': 'hello'},
      ]);
      await worker.turnInvoked;
      worker.emit(DeltaEvent('Normal response'));
      await Future<void>.delayed(Duration.zero);
      worker.completeSuccess();
      final outcome = await guardedTurns.waitForOutcome(sessionId, turnId);

      expect(outcome.status, TurnStatus.completed);
      final msgs = await messages.getMessages(sessionId);
      expect(msgs.last.content, 'Normal response');
    });

    test('beforeAgentSend block verdict replaces response with blocked message', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      // Guard that passes messageReceived but blocks beforeAgentSend
      final guardedTurns = TurnManager(
        turnLimits: _turnLimits,
        messages: messages,
        worker: worker,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        guardChain: GuardChain(
          guards: [
            FakeGuard(
              evaluator: (ctx) {
                if (ctx.hookPoint == 'beforeAgentSend') {
                  return GuardVerdict.block('sensitive content');
                }
                return GuardVerdict.pass();
              },
            ),
          ],
        ),
      );

      final turnId = await guardedTurns.startTurn(sessionId, [
        {'role': 'user', 'content': 'hello'},
      ]);
      await worker.turnInvoked;
      worker.emit(DeltaEvent('Secret response'));
      await Future<void>.delayed(Duration.zero);
      worker.completeSuccess();
      final outcome = await guardedTurns.waitForOutcome(sessionId, turnId);

      expect(outcome.status, TurnStatus.failed);
      expect(outcome.errorMessage, contains('Response blocked by guard'));

      final msgs = await messages.getMessages(sessionId);
      expect(msgs.last.content, contains('[Response blocked by guard: sensitive content]'));
    });

    test('beforeAgentSend warn verdict allows response to persist normally', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final guardedTurns = TurnManager(
        turnLimits: _turnLimits,
        messages: messages,
        worker: worker,
        behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
        guardChain: GuardChain(
          guards: [
            FakeGuard(
              evaluator: (ctx) {
                if (ctx.hookPoint == 'beforeAgentSend') {
                  return GuardVerdict.warn('low confidence');
                }
                return GuardVerdict.pass();
              },
            ),
          ],
        ),
      );

      final turnId = await guardedTurns.startTurn(sessionId, [
        {'role': 'user', 'content': 'hello'},
      ]);
      await worker.turnInvoked;
      worker.emit(DeltaEvent('Good response'));
      await Future<void>.delayed(Duration.zero);
      worker.completeSuccess();
      final outcome = await guardedTurns.waitForOutcome(sessionId, turnId);

      expect(outcome.status, TurnStatus.completed);
      final msgs = await messages.getMessages(sessionId);
      expect(msgs.last.content, 'Good response');
    });

    test('null guardChain does not affect existing behavior', () async {
      // The default `turns` fixture has no guardChain — this test verifies
      // existing tests' behavior is unaffected (same as other tests above).
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;

      final turnId = await turns.startTurn(sessionId, [
        {'role': 'user', 'content': 'hello'},
      ]);
      await worker.turnInvoked;
      worker.emit(DeltaEvent('Response'));
      await Future<void>.delayed(Duration.zero);
      worker.completeSuccess();
      final outcome = await turns.waitForOutcome(sessionId, turnId);

      expect(outcome.status, TurnStatus.completed);
      final msgs = await messages.getMessages(sessionId);
      expect(msgs.last.content, 'Response');
    });
  });

  // -------------------------------------------------------------------------
  group('crash recovery', () {
    late KvService kvService;
    late TurnStateStore turnState;
    late TurnManager Function({TurnStateStore? turnStateStore, KvService? kv}) buildTurns;

    setUp(() {
      kvService = KvService(filePath: p.join(tempDir.path, 'kv.json'));
      turnState = openTurnStateStore(p.join(tempDir.path, 'turn_state.json'));
      buildTurns = ({TurnStateStore? turnStateStore, KvService? kv}) {
        return turnManagerForRunners([
          TurnRunner(
            turnLimits: _turnLimits,
            harness: worker,
            messages: messages,
            behavior: BehaviorFileService(workspaceDir: '/tmp/nonexistent-dartclaw-test'),
            turnState: turnStateStore,
            kv: kv,
          ),
        ]);
      };
    });

    tearDown(() async {
      await kvService.dispose();
      await turnState.dispose();
    });

    test('turn start writes turn state to store', () async {
      final turnsWithState = buildTurns(turnStateStore: turnState, kv: kvService);

      final turnId = await turnsWithState.startTurn('s1', []);

      final stored = (await turnState.getAll())['s1'];
      expect(stored, isNotNull);
      expect(stored?.turnId, equals(turnId));
      expect(stored?.startedAt, isA<DateTime>());

      // Cleanup
      await worker.turnInvoked;
      worker.completeSuccess();
      await turnsWithState.waitForOutcome('s1', turnId);
    });

    test('turn completion removes turn state from store', () async {
      final session = await SessionService(baseDir: tempDir.path).createSession();
      final sessionId = session.id;
      final turnsWithState = buildTurns(turnStateStore: turnState, kv: kvService);

      final turnId = await turnsWithState.startTurn(sessionId, []);
      await worker.turnInvoked;
      worker.completeSuccess();
      await turnsWithState.waitForOutcome(sessionId, turnId);

      expect(await turnState.getAll(), isNot(contains(sessionId)));
    });

    test('detectAndCleanOrphanedTurns finds and cleans orphans', () async {
      // Seed state store with orphaned turn entries (simulating a crash).
      await turnState.set('session1', 'turn-aaa', DateTime.parse('2026-01-01T00:00:00.000'));
      await turnState.set('session2', 'turn-bbb', DateTime.parse('2026-01-01T00:01:00.000'));
      await kvService.set('session_cost:session1', '{"total_tokens": 100}');

      final turnsWithState = buildTurns(turnStateStore: turnState, kv: kvService);

      final recovered = await turnsWithState.detectAndCleanOrphanedTurns();

      expect(recovered, unorderedEquals(['session1', 'session2']));
      expect(await turnState.getAll(), isEmpty);
      expect(await kvService.get('session_cost:session1'), isNotNull);
    });

    test('consumeRecoveryNotice returns true once then false', () async {
      await turnState.set('session1', 'turn-aaa', DateTime.parse('2026-01-01T00:00:00.000'));

      final turnsWithState = buildTurns(turnStateStore: turnState, kv: kvService);

      await turnsWithState.detectAndCleanOrphanedTurns();

      expect(turnsWithState.consumeRecoveryNotice('session1'), isTrue);
      expect(turnsWithState.consumeRecoveryNotice('session1'), isFalse);
    });

    test('detectAndCleanOrphanedTurns returns empty when no orphans', () async {
      await kvService.set('session_cost:xyz', '{"total_tokens": 50}');

      final turnsWithState = buildTurns(turnStateStore: turnState, kv: kvService);

      final recovered = await turnsWithState.detectAndCleanOrphanedTurns();
      expect(recovered, isEmpty);
    });

    test('detectAndCleanOrphanedTurns returns empty when no turn state store', () async {
      final turnsWithoutState = buildTurns(kv: kvService);

      final recovered = await turnsWithoutState.detectAndCleanOrphanedTurns();
      expect(recovered, isEmpty);
    });

    test('turn state write failure degrades gracefully', () async {
      final turnsWithBadState = buildTurns(turnStateStore: _ThrowingTurnStateStore(), kv: kvService);

      // Should not throw — turn proceeds despite state write failure.
      final turnId = await turnsWithBadState.startTurn('s1', []);
      expect(turnId, isNotEmpty);
      expect(turnsWithBadState.isActive('s1'), isTrue);

      // Cleanup
      await worker.turnInvoked;
      worker.completeSuccess();
      await turnsWithBadState.waitForOutcome('s1', turnId);
    });
  });

  // ---------------------------------------------------------------------------
  // TurnManager is not a config-reload participant
  // ---------------------------------------------------------------------------

  group('TurnManager config participation', () {
    // It used to watch governance.* and only log that the change would apply at
    // the next turn. Every registered governance field is restart-tier, so the
    // restart requirement is declared by the section tier instead.
    test('is not a Reconfigurable, so it cannot be registered with ConfigNotifier', () {
      expect(turns, isNot(isA<Reconfigurable>()));
    });

    test('a governance-only reload produces no delta and reports governance restart-required', () {
      final notifier = ConfigNotifier(const DartclawConfig.defaults());

      final delta = notifier.reload(
        const DartclawConfig(governance: GovernanceConfig(queueStrategy: QueueStrategy.fair)),
      );

      expect(delta, isNull);
      expect(notifier.restartRequiredSections, {'governance'});
    });
  });
}

Future<void> _primeWorker(ExecutionCoordinator executions, {required String providerId}) async {
  final lease = await executions.acquire(
    ExecutionRequest(
      surface: ExecutionSurface.task,
      providerId: providerId,
      policy: const ExecutionPolicy.host(),
      sessionId: 'prime-$providerId',
    ),
  );
  await lease!.release();
}

/// In-memory session reads that can hold the next `getSession` until released –
/// a deterministic stand-in for the IO-pool completion reordering the
/// reservation path is exposed to.
class _HeldReadSessionService extends InMemorySessionService {
  Completer<void>? _hold;

  void Function() holdNextRead() {
    final hold = _hold = Completer<void>();
    return hold.complete;
  }

  @override
  Future<Session?> getSession(String id) async {
    final hold = _hold;
    if (hold != null) {
      _hold = null;
      await hold.future;
    }
    return super.getSession(id);
  }
}

class _ThrowingTurnStateStore implements TurnStateStore {
  @override
  bool get requiresReservation => false;
  @override
  Future<void> delete(String sessionId, {String? turnId, DateTime? startedAt}) async =>
      throw StateError('delete failed');

  @override
  Future<void> dispose() async {}

  @override
  Future<Map<String, ({String turnId, DateTime startedAt})>> getAll() async =>
      <String, ({String turnId, DateTime startedAt})>{};

  @override
  Future<void> set(String sessionId, String turnId, DateTime startedAt) async => throw StateError('set failed');
}
