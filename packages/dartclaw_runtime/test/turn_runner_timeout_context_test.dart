import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnRunner;
import 'package:dartclaw_runtime/src/observability/usage_tracker.dart' show UsageEvent;
import 'package:dartclaw_runtime/src/turn_runner.dart' show TurnRunner;
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnRunner;
import 'package:fake_async/fake_async.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'turn_runner_test_support.dart';

class _ContextAwareHarness extends FakeAgentHarness implements HarnessTurnContextSink {
  final contexts = <HarnessTurnContext?>[];

  @override
  HarnessTurnContext? get activeTurnContext => contexts.lastOrNull;

  @override
  void setTurnContext(HarnessTurnContext? context) => contexts.add(context);
}

class _FakeTime {
  static final _initialTime = DateTime(2026);
  final _async = FakeAsync(initialTime: _initialTime);

  DateTime now() => _async.getClock(_initialTime).now();

  Timer create(Duration duration, void Function() callback) => _async.run((_) => Timer(duration, callback));

  Future<void> elapse(Duration duration) async {
    await pumpEventQueue();
    _async.elapse(duration);
    await pumpEventQueue();
  }
}

final class _RecordingUsageTracker extends UsageTracker {
  new({required super.dataDir});

  final recorded = Completer<UsageEvent>();

  @override
  Future<void> record(
    UsageEvent event, {
    String? attemptId,
    TurnResult? result,
    bool estimated = false,
    bool reportsCost = true,
  }) async => recorded.complete(event);
}

void main() {
  late Directory tempDir;
  late String workspaceDir;
  late SessionService sessions;
  late MessageService messages;
  late TurnStateStore turnState;
  late KvService kv;
  late _FakeTime time;
  late List<AgentHarness> workers;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('turn_runner_timeout_context_test_');
    final sessionsDir = p.join(tempDir.path, 'sessions');
    workspaceDir = p.join(tempDir.path, 'workspace');
    Directory(sessionsDir).createSync(recursive: true);
    Directory(workspaceDir).createSync(recursive: true);
    sessions = SessionService(baseDir: sessionsDir);
    messages = MessageService(baseDir: sessionsDir);
    turnState = openTurnStateStore(p.join(tempDir.path, 'turn_state.json'));
    kv = KvService(filePath: p.join(tempDir.path, 'kv.json'));
    time = _FakeTime();
    workers = [];
  });

  tearDown(() async {
    await messages.dispose();
    for (final worker in workers) {
      await worker.dispose();
    }
    await turnState.dispose();
    await kv.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  TurnRunner buildRunner(
    AgentHarness worker, {
    Duration stallTimeout = Duration.zero,
    TurnProgressAction stallAction = TurnProgressAction.warn,
    Duration turnTimeout = const Duration(minutes: 30),
    ContextMonitor? contextMonitor,
    UsageTracker? usageTracker,
  }) {
    workers.add(worker);
    return TurnRunner(
      turnLimits: TurnLimitsConfig(stallTimeout: stallTimeout, stallAction: stallAction, turnTimeout: turnTimeout),
      harness: worker,
      messages: messages,
      behavior: BehaviorFileService(workspaceDir: workspaceDir),
      sessions: sessions,
      turnState: turnState,
      kv: kv,
      contextMonitor: contextMonitor,
      usageTracker: usageTracker,
      turnMonitorTimerFactory: time.create,
      turnMonitorNow: time.now,
    );
  }

  test('delegated usage reaches observers while context keeps the root input measure', () async {
    final worker = ContextReadingHarness();
    SessionContextTelemetry? telemetry;
    final usageTracker = _RecordingUsageTracker(dataDir: tempDir.path);
    final runner = buildRunner(worker, usageTracker: usageTracker);
    runner.setContextTelemetryObserver((value) async => telemetry = value);
    final session = await sessions.getOrCreateMainSession();
    final request = await messages.insertMessage(sessionId: session.id, role: 'user', content: 'Delegate');
    unawaited(() async {
      await worker.turnInvoked;
      worker.emit(ProviderContextStartedEvent(false));
      worker.emit(ContextReadingBridgeEvent(100, 1000));
      worker.completeSuccess(
        const TurnResult(
          inputTokens: 100,
          outputTokens: 88,
          providerInput: ProviderTurnInput.fresh,
          claudeUsageSnapshot: ClaudeUsageSnapshot(
            nativeSessionId: 'native-1',
            models: {
              'root': ClaudeModelUsage(input: 100, output: 88, cacheRead: 0, cacheWrite: 0),
              'delegate': ClaudeModelUsage(input: 400, output: 633, cacheRead: 20, cacheWrite: 10),
            },
            totalCostUsd: 0.5,
          ),
        ),
      );
    }());
    final turnId = await runner.startTurn(session.id, [
      {'role': 'user', 'content': request.content, admittedRequestIdKey: request.id},
    ]);
    final outcome = await runner.waitForOutcome(session.id, turnId);
    final observed = await usageTracker.recorded.future;
    expect(outcome.inputTokens, 500);
    expect(outcome.outputTokens, 721);
    expect(outcome.tokenUsageComplete, isTrue);
    expect(observed.inputTokens, 500);
    expect(observed.outputTokens, 721);
    expect(observed.tokenUsageComplete, isTrue);
    expect((telemetry?.usedTokens, telemetry?.contextWindowTokens), (100, 1000));
  });

  test('effective provider backstop survives an override and its runner timer cannot win after return', () async {
    final worker = _ContextAwareHarness();
    final runner = buildRunner(worker);
    scheduleTurnCompletion(worker, responseText: 'journaled');
    final session = await sessions.getOrCreateMainSession();

    final turnId = await runner.startTurn(
      session.id,
      const [
        {'role': 'user', 'content': 'journal'},
      ],
      source: 'cron',
      agentName: 'cron:memory-journal',
      turnTimeout: const Duration(milliseconds: 200),
    );
    final outcome = await runner.waitForOutcome(session.id, turnId);
    await time.elapse(const Duration(milliseconds: 200));

    expect(worker.contexts, hasLength(2));
    expect(worker.contexts.first?.sessionId, session.id);
    expect(worker.contexts.first?.turnId, turnId);
    expect(worker.contexts.first?.source, 'cron');
    expect(worker.contexts.first?.agentName, 'cron:memory-journal');
    expect(worker.contexts.first?.turnTimeout, const Duration(seconds: 60, milliseconds: 200));
    expect(worker.contexts.last, isNull);
    expect(outcome.status, TurnStatus.completed);
    expect((await runner.waitForOutcome(session.id, turnId)).status, TurnStatus.completed);
  });

  test('trusted turn context: the provenance reserved with a turn is set on the harness and cleared with it', () async {
    final worker = _ContextAwareHarness();
    final runner = buildRunner(worker);
    final session = await sessions.getOrCreateMainSession();
    final first = TurnProvenance.channel(
      channelType: ChannelType.googlechat,
      recipientId: 'spaces/AAA',
      threadId: 'spaces/AAA/threads/T1',
      sessionKey: 'key-1',
      senderId: 'users/1',
    );

    scheduleTurnCompletion(worker, responseText: 'one');
    var turnId = await runner.startTurn(session.id, const [
      {'role': 'user', 'content': 'one'},
    ], provenance: first);
    await runner.waitForOutcome(session.id, turnId);
    scheduleTurnCompletion(worker, responseText: 'two');
    turnId = await runner.startTurn(session.id, const [
      {'role': 'user', 'content': 'two'},
    ]);
    await runner.waitForOutcome(session.id, turnId);

    expect(worker.contexts.map((context) => context?.provenance), [first, null, null, null]);
  });

  test('the harness loses turn authority when the provider returns, before usage accounting completes', () async {
    final worker = _ContextAwareHarness();
    final runner = buildRunner(worker);
    final accountingStarted = Completer<void>();
    final finishAccounting = Completer<void>();
    runner.setContextTelemetryObserver((_) async {
      accountingStarted.complete();
      await finishAccounting.future;
    });
    final session = await sessions.getOrCreateMainSession();
    final turnId = await runner.startTurn(session.id, [
      {'role': 'user', 'content': 'run the provider turn'},
    ]);

    await worker.turnInvoked;
    final dispatchedTurn = worker.activeTurnContext?.turnId;
    worker.completeSuccess(const TurnResult(inputTokens: 7, outputTokens: 3));
    await accountingStarted.future;
    final contextDuringAccounting = worker.activeTurnContext;
    final stillSettling = runner.isActive(session.id);
    finishAccounting.complete();
    final outcome = await runner.waitForOutcome(session.id, turnId);

    expect(dispatchedTurn, turnId);
    expect(contextDuringAccounting, isNull);
    expect(stillSettling, isTrue);
    expect((outcome.status, outcome.inputTokens, outcome.outputTokens), (TurnStatus.completed, 7, 3));
  });

  test('turn timeout cancels once with wall-clock attribution', () async {
    final worker = FakeAgentHarness();
    final runner = buildRunner(worker, turnTimeout: const Duration(milliseconds: 200));
    final session = await sessions.getOrCreateMainSession();
    final turnId = await runner.startTurn(session.id, [
      {'role': 'user', 'content': 'run past the wall-clock budget'},
    ]);
    await worker.turnInvoked;
    worker.emit(DeltaEvent('progress does not reset wall clock'));

    await time.elapse(const Duration(milliseconds: 200));
    final outcome = await runner.waitForOutcome(session.id, turnId).timeout(const Duration(seconds: 5));

    expect(outcome.status, TurnStatus.cancelled);
    expect(outcome.limitBreach, TurnLimitBreach.turnTimeout);
    expect(outcome.errorMessage, contains('wall-clock'));
    expect(runner.isActive(session.id), isFalse);
  });

  test('turn timeout wins when the effective wall and stall budgets are equal', () async {
    final worker = FakeAgentHarness();
    final runner = buildRunner(
      worker,
      stallTimeout: const Duration(milliseconds: 200),
      stallAction: TurnProgressAction.cancel,
      turnTimeout: const Duration(seconds: 1),
    );
    final stallEvents = <TurnStallProgressEvent>[];
    final subscription = runner.progressEvents.listen((event) {
      if (event is TurnStallProgressEvent) stallEvents.add(event);
    });
    addTearDown(subscription.cancel);
    final session = await sessions.getOrCreateMainSession();
    final turnId = await runner.startTurn(session.id, [
      {'role': 'user', 'content': 'use deterministic attribution'},
    ], turnTimeout: const Duration(milliseconds: 200));
    await worker.turnInvoked;

    await time.elapse(const Duration(milliseconds: 200));
    final outcome = await runner.waitForOutcome(session.id, turnId);

    expect(outcome.limitBreach, TurnLimitBreach.turnTimeout);
    expect(stallEvents, isEmpty);
  });

  test('provider progress cannot suspend stall without an approval event', () async {
    final worker = FakeAgentHarness();
    final runner = buildRunner(
      worker,
      stallTimeout: const Duration(milliseconds: 200),
      stallAction: TurnProgressAction.cancel,
      turnTimeout: Duration.zero,
    );
    final session = await sessions.getOrCreateMainSession();
    final turnId = await runner.startTurn(session.id, [
      {'role': 'user', 'content': 'do not trust provider progress as approval state'},
    ]);
    await worker.turnInvoked;
    worker.emit(ProviderProgressBridgeEvent(kind: 'approval_pending', text: 'provider-controlled progress'));

    await time.elapse(const Duration(milliseconds: 200));
    final outcome = await runner.waitForOutcome(session.id, turnId);

    expect(outcome.limitBreach, TurnLimitBreach.stall);
  });

  test('provider progress cannot resume stall while an approval remains unresolved', () async {
    final worker = FakeAgentHarness();
    final runner = buildRunner(
      worker,
      stallTimeout: const Duration(milliseconds: 200),
      stallAction: TurnProgressAction.cancel,
      turnTimeout: Duration.zero,
    );
    final session = await sessions.getOrCreateMainSession();
    final turnId = await runner.startTurn(session.id, [
      {'role': 'user', 'content': 'wait for approval'},
    ]);
    await worker.turnInvoked;
    worker.emit(ToolApprovalWaitEvent(requestId: 'approval-with-progress', toolName: 'shell'));
    worker.emit(ProviderProgressBridgeEvent(kind: 'provider_turn', text: 'still waiting'));

    await time.elapse(const Duration(milliseconds: 400));
    expect(runner.isActiveTurn(session.id, turnId), isTrue);

    worker.emit(ToolApprovalResolvedEvent(requestId: 'approval-with-progress'));
    await time.elapse(const Duration(milliseconds: 200));
    final outcome = await runner.waitForOutcome(session.id, turnId);

    expect(outcome.limitBreach, TurnLimitBreach.stall);
  });

  test('a tool call in flight holds the stall clock, which restarts when the last one completes', () async {
    final worker = FakeAgentHarness();
    final runner = buildRunner(
      worker,
      stallTimeout: const Duration(milliseconds: 200),
      stallAction: TurnProgressAction.cancel,
      turnTimeout: Duration.zero,
    );
    final session = await sessions.getOrCreateMainSession();
    final turnId = await runner.startTurn(session.id, [
      {'role': 'user', 'content': 'run two long, silent tool calls'},
    ]);
    await worker.turnInvoked;
    worker.emit(ToolUseEvent(toolName: 'Agent', toolId: 'call-subagent', input: const {}));
    worker.emit(ToolUseEvent(toolName: 'Bash', toolId: 'call-build', input: const {}));

    await time.elapse(const Duration(seconds: 1));
    expect(runner.isActiveTurn(session.id, turnId), isTrue);

    worker.emit(ToolResultEvent(toolId: 'call-build', output: 'built', isError: false));
    await time.elapse(const Duration(milliseconds: 400));
    expect(runner.isActiveTurn(session.id, turnId), isTrue);

    worker.emit(ToolResultEvent(toolId: 'call-subagent', output: 'done', isError: false));
    await time.elapse(const Duration(milliseconds: 199));
    expect(runner.isActiveTurn(session.id, turnId), isTrue);
    await time.elapse(const Duration(milliseconds: 1));
    final outcome = await runner.waitForOutcome(session.id, turnId);

    expect(outcome.limitBreach, TurnLimitBreach.stall);
  });

  test('outstanding background tasks hold the stall clock, which restarts when none remain', () async {
    final worker = FakeAgentHarness();
    final runner = buildRunner(
      worker,
      stallTimeout: const Duration(milliseconds: 200),
      stallAction: TurnProgressAction.cancel,
      turnTimeout: Duration.zero,
    );
    final session = await sessions.getOrCreateMainSession();
    final turnId = await runner.startTurn(session.id, [
      {'role': 'user', 'content': 'launch two background subagents and wait for them'},
    ]);
    await worker.turnInvoked;
    // A background Agent call returns at once, so no tool call stays in flight while it works.
    worker.emit(ToolUseEvent(toolName: 'Agent', toolId: 'call-launch', input: const {}));
    worker.emit(BackgroundTasksOutstandingEvent(count: 2));
    worker.emit(ToolResultEvent(toolId: 'call-launch', output: 'launched', isError: false));

    await time.elapse(const Duration(seconds: 1));
    expect(runner.isActiveTurn(session.id, turnId), isTrue);

    worker.emit(BackgroundTasksOutstandingEvent(count: 1));
    await time.elapse(const Duration(milliseconds: 400));
    expect(runner.isActiveTurn(session.id, turnId), isTrue);

    worker.emit(BackgroundTasksOutstandingEvent(count: 0));
    await time.elapse(const Duration(milliseconds: 199));
    expect(runner.isActiveTurn(session.id, turnId), isTrue);
    await time.elapse(const Duration(milliseconds: 1));
    final outcome = await runner.waitForOutcome(session.id, turnId);

    expect(outcome.limitBreach, TurnLimitBreach.stall);
  });

  test('the turn timeout still ends a turn whose background task never finishes', () async {
    final worker = FakeAgentHarness();
    final runner = buildRunner(
      worker,
      stallTimeout: const Duration(milliseconds: 200),
      stallAction: TurnProgressAction.cancel,
      turnTimeout: const Duration(seconds: 1),
    );
    final session = await sessions.getOrCreateMainSession();
    final turnId = await runner.startTurn(session.id, [
      {'role': 'user', 'content': 'launch a background subagent that hangs'},
    ]);
    await worker.turnInvoked;
    worker.emit(BackgroundTasksOutstandingEvent(count: 1));

    await time.elapse(const Duration(milliseconds: 999));
    expect(runner.isActiveTurn(session.id, turnId), isTrue);
    await time.elapse(const Duration(milliseconds: 1));
    final outcome = await runner.waitForOutcome(session.id, turnId);

    expect(outcome.limitBreach, TurnLimitBreach.turnTimeout);
  });

  test('the turn timeout still ends a turn whose tool call never completes', () async {
    final worker = FakeAgentHarness();
    final runner = buildRunner(
      worker,
      stallTimeout: const Duration(milliseconds: 200),
      stallAction: TurnProgressAction.cancel,
      turnTimeout: const Duration(seconds: 1),
    );
    final session = await sessions.getOrCreateMainSession();
    final turnId = await runner.startTurn(session.id, [
      {'role': 'user', 'content': 'hang inside a tool call'},
    ]);
    await worker.turnInvoked;
    worker.emit(ToolUseEvent(toolName: 'Bash', toolId: 'call-hung', input: const {}));

    // Five stall budgets pass with no output while the call runs; only the turn timeout ends it.
    await time.elapse(const Duration(milliseconds: 999));
    expect(runner.isActiveTurn(session.id, turnId), isTrue);
    await time.elapse(const Duration(milliseconds: 1));
    final outcome = await runner.waitForOutcome(session.id, turnId);

    expect(outcome.limitBreach, TurnLimitBreach.turnTimeout);
  });
}
