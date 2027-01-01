import 'dart:async';
import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/src/task/task_budget_policy.dart' show lastFailureKindKey;
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnManager;
import 'package:dartclaw_runtime/src/turn_runner.dart' show TurnRunner, TurnRunnerCancellation;
import 'package:dartclaw_runtime/src/turn_wait_status.dart' show TurnCancelReason;
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show
        FakeAgentHarness,
        FakeCodexProcess,
        InMemoryTaskEventService,
        InMemoryTurnTraceService,
        InMemoryWorkflowStepExecutionRepository,
        defaultCommandProbe,
        noOpDelay,
        respondToLatestThreadStart,
        startHarness;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowTaskConfig, executionEnvelopeMarkerKey, executionEnvelopeVersion, verdictPreset;
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import 'task_executor_test_support.dart';

final _summaryEnvelopeSchema = <String, dynamic>{
  'type': 'object',
  'additionalProperties': false,
  'required': ['outputs', 'step_outcome'],
  'properties': {
    'outputs': {
      'type': 'object',
      'additionalProperties': false,
      'required': ['summary'],
      'properties': {
        'summary': {'type': 'string'},
      },
    },
    'step_outcome': {
      'type': 'object',
      'additionalProperties': false,
      'required': ['outcome', 'reason'],
      'properties': {
        'outcome': {
          'type': 'string',
          'enum': ['succeeded', 'failed', 'needsInput'],
        },
        'reason': {'type': 'string'},
      },
    },
  },
};

final _finalizerEnvelopeOutput = <String, dynamic>{
  'outputs': {'summary': 'final'},
  'step_outcome': {'outcome': 'succeeded', 'reason': 'ok'},
};

// Captured malformed reply with an unclosed object and nested `step_outcome`.
const _unclosedIncidentEnvelope =
    '{"outputs":{"review_result":{"primaryFinding":{"id":"F1","routing":"Fix","evidence":"The report reta'
    'ins a HIGH finding but labels the code review Ready; code-mode readiness rules require Needs Fixes f'
    'or any HIGH finding."},"cosmeticRoutedFix":false,"coverage":["scope and finding contract","readiness'
    ' versus severity counts","coverage-proof presence","verification limitations","cosmetic comment quot'
    'e"],"reportPath":"ingest-code-review-doc-review-codex-2026-09-13.md","verdict":"Needs Significant Re'
    'work"},"step_outcome":{"outcome":"succeeded","reason":"The document review report was written."}}';

Future<String> _lastUserMessage(WorkflowTaskExecutorTestContext context, String taskId) async {
  final task = (await context.tasks.get(taskId))!;
  return (await context.messages.getMessages(task.sessionId!)).lastWhere((message) => message.role == 'user').content;
}

final class _TurnTimerFakeTime {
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

void main() {
  late FakeAgentHarness harness;
  late AgentHarness? workerHarness;
  late _PausingUserMessageService pausingMessages;
  late WorkflowTaskExecutorTestContext context;
  late ExecutionCoordinator executions;
  late TaskExecutor executor;
  late EventBus eventBus;
  late TurnRunner timedRunner;
  late List<ExecutionRequest> workerRequests;
  late Completer<void>? workerAcquisitionEntered;
  late Completer<void>? releaseWorkerAcquisition;

  setUp(() async {
    harness = FakeAgentHarness(
      supportsStructuredOutput: true,
      supportsProviderSessionResume: true,
      supportsCachedTokens: true,
    );
    workerHarness = null;
    context = WorkflowTaskExecutorTestContext(harness);
    await context.setUp(
      messageServiceFactory: (baseDir) => pausingMessages = _PausingUserMessageService(baseDir: baseDir),
    );
    eventBus = EventBus();
    workerRequests = [];
    workerAcquisitionEntered = null;
    releaseWorkerAcquisition = null;
    final primary = context.turns.executions.primary!;
    executions = ExecutionCoordinator(
      providerCapacities: const {'claude': 1, 'codex': 1},
      primary: primary,
      admitExecution: (request) => primary.admitTurn(request.sessionId, isHumanInput: request.isHumanInput),
      releaseAdmission: primary.releaseAdmission,
      createWorker: (request) async {
        final acquisitionEntered = workerAcquisitionEntered;
        if (acquisitionEntered != null) {
          acquisitionEntered.complete();
          await releaseWorkerAcquisition!.future;
        }
        workerRequests.add(request);
        return TurnRunner(
          turnLimits: const TurnLimitsConfig.defaults(),
          harness: workerHarness ?? harness,
          messages: context.messages,
          behavior: BehaviorFileService(workspaceDir: context.workspaceDir),
          sessions: context.sessions,
          kv: context.kvService,
          providerId: request.providerId,
          executionPolicy: request.policy,
        );
      },
    );
    final factory = HarnessFactory()
      ..register(
        'claude',
        (_) => FakeAgentHarness(supportsStructuredOutput: true, supportsProviderSessionResume: true),
      );
    executor = context.buildExecutor(
      turnManager: TurnManager.fromCoordinator(turnLimits: const TurnLimitsConfig.defaults(), coordinator: executions),
      harnessFactory: factory,
      eventBus: eventBus,
    );
  });

  tearDown(() async {
    await executor.stop();
    await executions.dispose();
    await context.tearDown();
  });

  Future<void> createStep(
    String id, {
    String? provider = 'claude',
    int? maxTokens,
    Map<String, dynamic> configJson = const {},
    Map<String, dynamic>? structuredSchema,
    List<String>? followUps,
    String? providerSessionId,
    String? workflowRunId,
    int maxRetries = 0,
  }) async {
    await context.tasks.create(
      id: id,
      title: 'Workflow step $id',
      description: 'Run $id.',
      autoStart: true,
      agentExecutionId: 'ae-$id',
      workflowRunId: workflowRunId ?? 'wf-$id',
      provider: provider,
      maxTokens: maxTokens,
      maxRetries: maxRetries,
      configJson: {'needsWorktree': false, ...configJson},
    );
    await context.seedWorkflowExecution(
      id,
      agentExecutionId: 'ae-$id',
      workflowRunId: workflowRunId ?? 'wf-$id',
      structuredSchema: structuredSchema,
      followUpPrompts: followUps,
      providerSessionId: providerSessionId,
    );
  }

  Future<TaskEventService> useEventRecorder({HarnessFactory? harnessFactory}) async {
    final eventService = InMemoryTaskEventService();
    addTearDown(eventService.close);
    await executor.stop();
    executor = context.buildExecutor(
      turnManager: TurnManager.fromCoordinator(turnLimits: const TurnLimitsConfig.defaults(), coordinator: executions),
      harnessFactory: harnessFactory,
      eventRecorder: TaskEventRecorder(eventService: eventService),
    );
    return eventService;
  }

  Future<_TurnTimerFakeTime> useTimedWorkflowGraph(TurnLimitsConfig limits) async {
    await executor.stop();
    await executions.dispose();
    harness = FakeAgentHarness(supportsStructuredOutput: true, supportsProviderSessionResume: true);
    final time = _TurnTimerFakeTime();
    final primary = context.turns.executions.primary!;
    executions = ExecutionCoordinator(
      providerCapacities: const {'claude': 1},
      primary: primary,
      admitExecution: (request) => primary.admitTurn(request.sessionId, isHumanInput: request.isHumanInput),
      releaseAdmission: primary.releaseAdmission,
      createWorker: (request) async {
        return timedRunner = TurnRunner(
          turnLimits: limits,
          harness: harness,
          messages: context.messages,
          behavior: BehaviorFileService(workspaceDir: context.workspaceDir),
          sessions: context.sessions,
          kv: context.kvService,
          providerId: request.providerId,
          executionPolicy: request.policy,
          turnMonitorTimerFactory: time.create,
          turnMonitorNow: time.now,
        );
      },
    );
    executor = context.buildExecutor(
      turnManager: TurnManager.fromCoordinator(turnLimits: limits, coordinator: executions),
      eventBus: eventBus,
    );
    return time;
  }

  Future<void> drive(List<TurnResult> results, {List<String> replies = const []}) async {
    await executor.pollOnce();
    for (var index = 0; index < results.length; index++) {
      await harness.turnInvoked.timeout(const Duration(seconds: 3));
      if (index < replies.length && replies[index].isNotEmpty) harness.emit(DeltaEvent(replies[index]));
      harness.completeSuccess(results[index]);
    }
    await executor.drain();
  }

  Future<void> drainAfterCleaningUpUnexpectedTurn() async {
    final drain = executor.drain();
    final unexpectedTurn = await Future.any([drain.then((_) => false), harness.turnInvoked.then((_) => true)]);
    if (unexpectedTurn) {
      harness.completeSuccess(const TurnResult());
      await drain;
    }
  }

  test('prompt chain and finalizer persist each role once and aggregate usage once', () async {
    final progress = <WorkflowCliTurnProgressEvent>[];
    final subscription = eventBus.on<WorkflowCliTurnProgressEvent>().listen(progress.add);
    addTearDown(subscription.cancel);
    await createStep(
      'prompt-chain',
      structuredSchema: _summaryEnvelopeSchema,
      followUps: ['Follow up one', 'Follow up two'],
    );

    await drive(
      [
        const TurnResult(
          providerSessionId: 'provider-session',
          providerInput: ProviderTurnInput.fresh,
          inputTokens: 100,
          outputTokens: 10,
        ),
        const TurnResult(
          providerSessionId: 'provider-session',
          providerInput: ProviderTurnInput.fresh,
          inputTokens: 200,
          outputTokens: 20,
        ),
        const TurnResult(
          providerSessionId: 'provider-session',
          providerInput: ProviderTurnInput.fresh,
          inputTokens: 300,
          outputTokens: 30,
        ),
        TurnResult(
          providerSessionId: 'provider-session',
          providerInput: ProviderTurnInput.fresh,
          structuredOutput: _finalizerEnvelopeOutput,
          inputTokens: 400,
          cacheReadTokens: 1200,
          outputTokens: 40,
        ),
      ],
      replies: const ['main reply', 'follow-up one reply', 'follow-up two reply'],
    );

    final task = (await context.tasks.get('prompt-chain'))!;
    expect(task.status, TaskStatus.review);
    final transcript = await context.messages.getMessages(task.sessionId!);
    expect(transcript.where((message) => message.role == 'user'), hasLength(4));
    expect(transcript.where((message) => message.role == 'assistant'), hasLength(4));
    expect(transcript.where((message) => message.role == 'system'), isEmpty);
    expect(transcript.map((message) => message.role), [
      'user',
      'assistant',
      'user',
      'assistant',
      'user',
      'assistant',
      'user',
      'assistant',
    ]);
    expect(transcript.last.content, jsonEncode(_finalizerEnvelopeOutput));
    final execution = await context.workflowStepExecutions.getByTaskId('prompt-chain');
    expect(execution?.providerSessionId, 'provider-session');
    expect(execution?.stepTokenBreakdown, containsPair('outputTokens', 100));
    expect(task.configJson.keys.where((key) => key.contains('Tokens')), isEmpty);
    expect(execution?.stepTokenBreakdown, containsPair('inputTokensNew', 1000));
    expect(execution?.stepTokenBreakdown, containsPair('cacheReadTokens', 1200));
    expect(execution?.stepTokenBreakdown, containsPair('tokenUsageComplete', false));
    expect(execution?.stepTokenBreakdown?['turnId'], isNotEmpty);
    expect(execution?.structuredOutput?[executionEnvelopeMarkerKey], executionEnvelopeVersion);
    expect(progress.map((event) => event.turnIndex), [1, 2, 3, 4]);
    expect(progress.map((event) => event.cumulativeTokens), [110, 330, 660, 1100]);

    final sessionCost = jsonDecode((await context.kvService.get('session_cost:${task.sessionId}'))!) as Map;
    expect(sessionCost['turn_count'], 4);
    expect(sessionCost['input_tokens'], 1000);
    expect(sessionCost['output_tokens'], 100);
  });

  test('workflow turn traces retain work and finalizer results', () async {
    final traces = InMemoryTurnTraceService();
    addTearDown(traces.dispose);
    executor = context.buildExecutor(
      turnManager: TurnManager.fromCoordinator(turnLimits: const TurnLimitsConfig.defaults(), coordinator: executions),
      traceService: traces,
    );
    await createStep('traced-step', structuredSchema: _summaryEnvelopeSchema);
    await executor.pollOnce();
    await harness.turnInvoked.timeout(const Duration(seconds: 3));
    harness.emit(ToolUseEvent(toolId: 'install', toolName: 'Bash', input: {'command': 'dart pub get'}));
    harness.emit(ToolResultEvent(toolId: 'install', output: 'DARTCLAW_ACCEPTANCE_EXIT=127\n', isError: true));
    await pumpEventQueue();
    harness.completeSuccess(
      const TurnResult(inputTokens: 100, providerSessionId: 'native', providerInput: ProviderTurnInput.fresh),
    );
    await harness.turnInvoked.timeout(const Duration(seconds: 3));
    harness.completeSuccess(TurnResult(inputTokens: 10, structuredOutput: _finalizerEnvelopeOutput));
    await executor.drain();

    expect((await context.tasks.get('traced-step'))?.status, TaskStatus.review);
    final recorded = await traces.query(taskId: 'traced-step');
    expect(recorded.traces, hasLength(2));
    expect(recorded.summary.totalInputTokens, 110);
    final call = recorded.traces.expand((trace) => trace.toolCalls).single;
    expect(call.result, 'DARTCLAW_ACCEPTANCE_EXIT=127\n');
    expect(call.arguments, contains('dart pub get'));
    expect(call.success, isFalse);
  });

  test('failed final ledger write leaves a sticky workflow receipt before the next follow-up', () async {
    final kvPath = context.kvService.filePath;
    await context.kvService.dispose();
    context.kvService = _FailingAccountingKv(filePath: kvPath);
    final failingKv = context.kvService as _FailingAccountingKv;
    TurnResult snapshot(int output, int rootOutput) => TurnResult(
      providerSessionId: 'native-1',
      providerInput: ProviderTurnInput.fresh,
      outputTokens: rootOutput,
      claudeUsageSnapshot: ClaudeUsageSnapshot(
        nativeSessionId: 'native-1',
        models: {'model': ClaudeModelUsage(input: 0, output: output, cacheRead: 0, cacheWrite: 0)},
        totalCostUsd: output / 1000,
      ),
    );
    await createStep('accounting-root', workflowRunId: 'wf-accounting');
    await executor.pollOnce();
    await harness.turnInvoked;
    harness.completeSuccess(snapshot(100, 100));
    await executor.drain();
    final root = (await context.tasks.get('accounting-root'))!;
    final rootExecution = (await context.workflowStepExecutions.getByTaskId(root.id))!;
    expect(rootExecution.providerSessionId, 'native-1');
    await createStep(
      'accounting-gap',
      followUps: ['T3'],
      providerSessionId: rootExecution.providerSessionId,
      workflowRunId: 'wf-accounting',
      configJson: {'_continueSessionId': root.sessionId},
    );
    failingKv.failWriteNumber = failingKv.writeCount + 2;
    await executor.pollOnce();
    await harness.turnInvoked;
    harness.completeSuccess(snapshot(130, 20));
    await harness.turnInvoked;
    var receipt = (await context.workflowStepExecutions.getByTaskId('accounting-gap'))!.stepTokenBreakdown!;
    expect(receipt['outputTokens'], 30);
    expect(receipt['tokenUsageComplete'], isFalse);
    expect(receipt['turnId'], isNotNull);
    harness.completeSuccess(snapshot(170, 25));
    await executor.drain();

    receipt = (await context.workflowStepExecutions.getByTaskId('accounting-gap'))!.stepTokenBreakdown!;
    expect(receipt['outputTokens'], 55);
    expect(receipt['tokenUsageComplete'], isFalse);
    final ledger = jsonDecode((await context.kvService.get('session_cost:${root.sessionId}'))!) as Map;
    expect(ledger['output_tokens'], 125);
    expect(ledger['token_usage_complete'], isFalse);
  });

  test('failed workflow receipt write prevents the next follow-up', () async {
    await executor.stop();
    context.workflowStepExecutions = _FailingReceiptRepository();
    executor = context.buildExecutor(
      turnManager: TurnManager.fromCoordinator(turnLimits: const TurnLimitsConfig.defaults(), coordinator: executions),
      eventBus: eventBus,
    );
    await createStep('receipt-fail', followUps: ['Must not run']);
    await executor.pollOnce();
    await harness.turnInvoked;
    harness.completeSuccess(const TurnResult(outputTokens: 30));
    await executor.drain();

    expect(harness.turnCallCount, 1);
    expect((await context.tasks.get('receipt-fail'))?.status, TaskStatus.failed);
    expect((await context.workflowStepExecutions.getByTaskId('receipt-fail'))?.stepTokenBreakdown, isNull);
  });

  test('schema-free multi-turn step leaves exactly one row per prompt and reply', () async {
    await createStep('schema-free-chain', followUps: ['Second', 'Third']);
    await drive(
      const [TurnResult(), TurnResult(), TurnResult()],
      replies: const ['First reply', 'Second reply', 'Third reply'],
    );

    final task = (await context.tasks.get('schema-free-chain'))!;
    expect(task.status, TaskStatus.review);
    final transcript = await context.messages.getMessages(task.sessionId!);
    expect(transcript.where((message) => message.role == 'user'), hasLength(3));
    expect(transcript.where((message) => message.role == 'assistant'), hasLength(3));
    expect(transcript, hasLength(6));
  });

  test('provider cancellation and failure preserve task outcome mapping', () async {
    await createStep('cancelled-step');
    await drive(const [TurnResult(stopReason: 'cancelled')]);
    expect((await context.tasks.get('cancelled-step'))?.status, TaskStatus.cancelled);

    await createStep('failed-step');
    await drive(const [TurnResult(stopReason: 'error', error: 'provider failed')]);
    expect((await context.tasks.get('failed-step'))?.status, TaskStatus.failed);
  });

  test('workflow override above the global budget governs initial and follow-up turns', () async {
    final time = await useTimedWorkflowGraph(
      const TurnLimitsConfig(stallTimeout: Duration.zero, turnTimeout: Duration(seconds: 2)),
    );
    await createStep(
      'larger-turn-budget',
      configJson: const {WorkflowTaskConfig.workflowTurnTimeoutSeconds: 10},
      followUps: const ['Continue after the global budget'],
    );

    await executor.pollOnce();
    await harness.turnInvoked;
    await time.elapse(const Duration(seconds: 3));
    expect(harness.hasPendingTurn, isTrue);
    harness.completeSuccess();

    await harness.turnInvoked;
    await time.elapse(const Duration(seconds: 3));
    expect(harness.hasPendingTurn, isTrue);
    harness.completeSuccess();
    await executor.drain();

    expect((await context.tasks.get('larger-turn-budget'))?.status, TaskStatus.review);
    expect(harness.turnCallCount, 2);
  });

  test('workflow override below the global budget fails through the task graph', () async {
    final time = await useTimedWorkflowGraph(
      const TurnLimitsConfig(stallTimeout: Duration.zero, turnTimeout: Duration(seconds: 10)),
    );
    await createStep('smaller-turn-budget', configJson: const {WorkflowTaskConfig.workflowTurnTimeoutSeconds: 2});

    await executor.pollOnce();
    await harness.turnInvoked;
    await time.elapse(const Duration(seconds: 2));
    await executor.drain();

    final task = (await context.tasks.get('smaller-turn-budget'))!;
    expect(task.status, TaskStatus.failed);
    expect(task.configJson['errorSummary'], contains('wall-clock'));
  });

  test('workflow zero override disables the global budget on initial and follow-up turns', () async {
    final time = await useTimedWorkflowGraph(
      const TurnLimitsConfig(stallTimeout: Duration.zero, turnTimeout: Duration(seconds: 2)),
    );
    await createStep(
      'disabled-turn-budget',
      configJson: const {WorkflowTaskConfig.workflowTurnTimeoutSeconds: 0},
      followUps: const ['Continue without a wall clock'],
    );

    await executor.pollOnce();
    await harness.turnInvoked;
    await time.elapse(const Duration(seconds: 20));
    expect(harness.hasPendingTurn, isTrue);
    harness.completeSuccess();

    await harness.turnInvoked;
    await time.elapse(const Duration(seconds: 20));
    expect(harness.hasPendingTurn, isTrue);
    harness.completeSuccess();
    await executor.drain();

    expect((await context.tasks.get('disabled-turn-budget'))?.status, TaskStatus.review);
    expect(harness.turnCallCount, 2);
  });

  test('breach kinds drive retry dedup while plain cancellation stays cancelled', () async {
    await useTimedWorkflowGraph(
      const TurnLimitsConfig(
        stallTimeout: Duration(milliseconds: 100),
        stallAction: TurnProgressAction.cancel,
        turnTimeout: Duration(milliseconds: 300),
      ),
    );
    await createStep('limit-retry', maxRetries: 3);

    Future<void> cancelFor(TurnLimitBreach breach) async {
      final sessionId = timedRunner.activeSessionIds.single;
      await timedRunner.cancelTurnById(
        sessionId,
        timedRunner.activeTurnId(sessionId)!,
        TurnCancelReason.automationCancel,
        enforceCanCancel: false,
        limitBreach: breach,
        limitBudget: const Duration(milliseconds: 100),
      );
    }

    await executor.pollOnce();
    await harness.turnInvoked;
    await cancelFor(TurnLimitBreach.stall);
    await executor.drain();
    var task = (await context.tasks.get('limit-retry'))!;
    expect(task.status, TaskStatus.queued, reason: '${task.configJson}');
    expect(task.retryCount, 1);
    expect(task.configJson[lastFailureKindKey], 'limit:stall');

    await executor.pollOnce();
    await harness.turnInvoked;
    await cancelFor(TurnLimitBreach.turnTimeout);
    await executor.drain();
    task = (await context.tasks.get('limit-retry'))!;
    expect(task.status, TaskStatus.queued);
    expect(task.retryCount, 2);
    expect(task.configJson[lastFailureKindKey], 'limit:turn-timeout');

    await executor.pollOnce();
    await harness.turnInvoked;
    await cancelFor(TurnLimitBreach.turnTimeout);
    await executor.drain();
    task = (await context.tasks.get('limit-retry'))!;
    expect(task.status, TaskStatus.failed);
    expect(task.retryCount, 2);

    await createStep('plain-cancel');
    await executor.pollOnce();
    await harness.turnInvoked;
    harness.completeSuccess(const TurnResult(stopReason: 'cancelled'));
    await executor.drain();
    expect((await context.tasks.get('plain-cancel'))!.status, TaskStatus.cancelled);
  });

  test('a failed workflow outcome wins a concurrent task cancellation', () async {
    await createStep('cancelled-then-failed');

    await executor.pollOnce();
    await harness.turnInvoked.timeout(const Duration(seconds: 3));
    await context.tasks.transition('cancelled-then-failed', TaskStatus.cancelled);
    harness.completeSuccess(const TurnResult(stopReason: 'error', error: 'provider failed'));
    await executor.drain();

    expect((await context.tasks.get('cancelled-then-failed'))?.status, TaskStatus.failed);
  });

  test('shutdown cancellation before the first workflow turn prevents provider execution', () async {
    await createStep('cancel-before-first');
    pausingMessages.pauseOnUserInsert(1);

    await executor.pollOnce();
    await pausingMessages.paused;
    await executor.cancelActive();
    pausingMessages.resume();
    await drainAfterCleaningUpUnexpectedTurn();

    expect(harness.turnCallCount, 0);
    expect((await context.tasks.get('cancel-before-first'))?.status, TaskStatus.cancelled);
  });

  test('shutdown cancellation waits for in-flight worker acquisition before snapshotting leased turns', () async {
    await createStep('cancel-during-acquisition');
    workerAcquisitionEntered = Completer<void>();
    releaseWorkerAcquisition = Completer<void>();

    final poll = executor.pollOnce();
    await workerAcquisitionEntered!.future;
    executor.stopPolling();
    var cancellationCompleted = false;
    final cancellation = executor.cancelActive().whenComplete(() => cancellationCompleted = true);
    await pumpEventQueue();
    final completedBeforeRegistration = cancellationCompleted;
    final callsBeforeRegistration = harness.turnCallCount;

    releaseWorkerAcquisition!.complete();
    await poll;
    await cancellation;
    await drainAfterCleaningUpUnexpectedTurn();

    expect(completedBeforeRegistration, isFalse);
    expect(callsBeforeRegistration, 0);
    expect(harness.turnCallCount, 0);
    expect((await context.tasks.get('cancel-during-acquisition'))?.status, TaskStatus.cancelled);
  });

  test('shutdown cancellation between workflow turns prevents the follow-up provider turn', () async {
    await createStep('cancel-between-turns', followUps: ['Must not run']);
    pausingMessages.pauseOnUserInsert(2);

    await executor.pollOnce();
    await harness.turnInvoked;
    harness.completeSuccess(const TurnResult());
    await pausingMessages.paused;
    await executor.cancelActive();
    pausingMessages.resume();
    await drainAfterCleaningUpUnexpectedTurn();

    expect(harness.turnCallCount, 1);
    expect((await context.tasks.get('cancel-between-turns'))?.status, TaskStatus.cancelled);
  });

  test('a follow-up prompt is refused when the preceding turn exhausts the budget', () async {
    await createStep('follow-up-budget', maxTokens: 50, followUps: ['Must not run']);

    await drive(const [TurnResult(inputTokens: 45, outputTokens: 10)], replies: const ['First reply']);

    final task = (await context.tasks.get('follow-up-budget'))!;
    expect(task.status, TaskStatus.failed);
    expect(harness.turnCallCount, 1);
    final transcript = await context.messages.getMessages(task.sessionId!);
    expect(transcript.map((message) => message.role), ['user', 'assistant']);
    expect(transcript.first.content, contains('Run follow-up-budget.'));
    expect(transcript.first.content, contains('### Working Directory'));
    expect(transcript.last.content, 'First reply');
    expect(transcript.map((message) => message.content).join('\n'), isNot(contains('Must not run')));
  });

  for (final (stage, limit, turns) in [('finalizer', 45, 1), ('re-ask', 55, 2)]) {
    test('an exhausted workflow budget blocks the $stage and preserves billed usage', () async {
      final id = 'budget-$stage';
      await createStep(id, maxTokens: limit, structuredSchema: _summaryEnvelopeSchema, maxRetries: 1);
      harness.structuredOutputResponse = _finalizerEnvelopeOutput;
      await executor.pollOnce();
      for (final (reply, input) in [('Working', 40), ('Missing envelope', 5)].take(turns)) {
        await harness.turnInvoked.timeout(const Duration(seconds: 3));
        harness.emit(DeltaEvent(reply));
        harness.completeSuccess(
          TurnResult(
            providerSessionId: 'native',
            providerInput: ProviderTurnInput.fresh,
            inputTokens: input,
            cacheReadTokens: 1200,
            outputTokens: 5,
          ),
        );
      }
      await drainAfterCleaningUpUnexpectedTurn();

      final task = (await context.tasks.get(id))!;
      expect(harness.turnCallCount, turns);
      expect(task.status, TaskStatus.failed);
      expect(task.retryCount, 0);
      expect(task.configJson['errorSummary'], contains('Budget exceeded'));
      final transcript = await context.messages.getMessages(task.sessionId!);
      expect(transcript.where((message) => message.role == 'user'), hasLength(turns));
      final execution = (await context.workflowStepExecutions.getByTaskId(id))!;
      expect(execution.stepTokenBreakdown, containsPair('inputTokensNew', limit - 5 * turns));
      expect(execution.stepTokenBreakdown, containsPair('outputTokens', 5 * turns));
      expect(execution.structuredOutput, isNull);
    });
  }

  test('the finalizer and its re-ask share the workflow budget warning', () async {
    await createStep('budget-warning', maxTokens: 100, structuredSchema: _summaryEnvelopeSchema);
    await drive(
      [
        const TurnResult(providerSessionId: 'native', providerInput: ProviderTurnInput.fresh, inputTokens: 80),
        const TurnResult(providerSessionId: 'native', providerInput: ProviderTurnInput.fresh, inputTokens: 5),
        TurnResult(inputTokens: 5, structuredOutput: _finalizerEnvelopeOutput),
      ],
      replies: const ['Working', 'Missing envelope'],
    );

    final task = (await context.tasks.get('budget-warning'))!;
    expect(task.status, TaskStatus.review);
    final transcript = await context.messages.getMessages(task.sessionId!);
    expect(transcript.where((message) => message.role == 'system').single.content, contains('80 of 100 tokens'));
    expect(transcript[2].role, 'system');
  });

  test('provider, model and effort inputs reach the harness seam', () async {
    await createStep(
      'turn-inputs',
      configJson: const {
        'model': 'claude-test-model',
        'effort': 'high',
        'allowedTools': ['shell', 'file_read'],
        'readOnly': true,
        WorkflowTaskConfig.workflowTurnTimeoutSeconds: 7,
      },
    );
    await drive(const [TurnResult()], replies: const ['done']);

    expect((await context.tasks.get('turn-inputs'))?.status, TaskStatus.review);
    expect(harness.lastModel, 'claude-test-model');
    expect(harness.lastEffort, 'high');
    expect(harness.lastDirectory, context.workspaceDir);
    expect(harness.lastAgentId, 'workflow-step');
    expect(workerRequests.single.providerId, 'claude');
    expect(workerRequests.single.allowedTools, ['shell', 'file_read']);
  });

  test('configured default provider is used for provider-less workflow work', () async {
    final defaultFactory = HarnessFactory()
      ..register('codex', (_) => FakeAgentHarness())
      ..register('claude', (_) => FakeAgentHarness());
    await executor.stop();
    executor = context.buildExecutor(
      turnManager: TurnManager.fromCoordinator(turnLimits: const TurnLimitsConfig.defaults(), coordinator: executions),
      harnessFactory: defaultFactory,
      limits: const TaskExecutorLimits(defaultProviderId: 'codex'),
    );
    await createStep('default-provider', provider: null);
    await drive(const [TurnResult()], replies: const ['done']);
    expect(workerRequests.single.providerId, 'codex');
  });

  test('structured finalizer is no-tools, read-only, schema-bound and capped', () async {
    await createStep('finalizer-contract', structuredSchema: _summaryEnvelopeSchema);
    await drive(
      [
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        TurnResult(
          providerSessionId: 'provider-session',
          providerInput: ProviderTurnInput.fresh,
          structuredOutput: _finalizerEnvelopeOutput,
        ),
      ],
      replies: const ['Working'],
    );

    expect((await context.tasks.get('finalizer-contract'))?.status, TaskStatus.review);
    expect(harness.lastProviderSessionId, 'provider-session');
    expect(harness.lastOutputSchema, _summaryEnvelopeSchema);
    // A provider-side schema rejection consumes a turn before the corrected reply.
    expect(harness.lastMaxTurns, 4);
    final request = workerRequests.single;
    expect(request.allowedTools, isNull);
  });

  test('Codex runs a structured workflow step on one ephemeral thread even with a durable home', () async {
    final process = FakeCodexProcess(completeExitOnKill: true);
    final codex = CodexHarness(
      cwd: context.workspaceDir,
      processFactory: (exe, args, {workingDirectory, environment, includeParentEnvironment = true}) async => process,
      commandProbe: defaultCommandProbe,
      delayFactory: noOpDelay,
      platformCapabilities: PlatformCapabilities(environment: {'HOME': context.workspaceDir}),
    );
    addTearDown(codex.dispose);
    await startHarness(codex, process);
    expect(codex.supportsProviderSessionResume, isTrue);
    workerHarness = codex;
    await createStep('ephemeral-finalizer', provider: 'codex', structuredSchema: _summaryEnvelopeSchema);

    await executor.pollOnce();
    await respondToLatestThreadStart(process);
    for (final (index, reply) in ['Working', jsonEncode(_finalizerEnvelopeOutput)].indexed) {
      await Stream<void>.periodic(const Duration(milliseconds: 10))
          .take(500)
          .firstWhere((_) => process.sentMessages.where((message) => message['method'] == 'turn/start').length > index);
      process.emitItemCompleted('agentMessage', 'reply-$index', {'text': reply, 'phase': 'final_answer'});
      process.emitTurnCompleted(inputTokens: 2, outputTokens: 3);
    }
    await executor.drain();

    final messages = process.sentMessages;
    final threadStart = messages.singleWhere((message) => message['method'] == 'thread/start');
    expect((threadStart['params'] as Map)['ephemeral'], isTrue);
    expect(messages.where((message) => message['method'] == 'thread/resume'), isEmpty);
    final turns = messages
        .where((message) => message['method'] == 'turn/start')
        .map((message) => message['params'] as Map);
    expect(turns.map((params) => params['threadId']), ['thread-123', 'thread-123']);
    expect(turns.first['outputSchema'], isNull);
    expect(turns.last['outputSchema'], _summaryEnvelopeSchema);
    final finalizerInput = (turns.last['input'] as List).single as Map;
    expect(finalizerInput['text'], isNot(contains('<conversation_history>')));
    final step = await context.workflowStepExecutions.getByTaskId('ephemeral-finalizer');
    expect(step?.providerSessionId, isNull);
    expect(step?.structuredOutput?['outputs'], _finalizerEnvelopeOutput['outputs']);
    expect((await context.tasks.get('ephemeral-finalizer'))?.status, TaskStatus.review);
  });

  test('missing provider session records validation failure without fabricating an envelope', () async {
    final factory = HarnessFactory()
      ..register(
        'claude',
        (_) => FakeAgentHarness(
          supportsStructuredOutput: true,
          supportsProviderSessionResume: true,
          supportsSessionContinuity: true,
        ),
      );
    final eventService = await useEventRecorder(harnessFactory: factory);
    await createStep('missing-session', structuredSchema: _summaryEnvelopeSchema);
    await drive(const [TurnResult()], replies: const ['Working']);

    expect(harness.lastRequestProviderSessionResume, isTrue);
    expect((await context.tasks.get('missing-session'))?.status, TaskStatus.failed);
    expect((await context.workflowStepExecutions.getByTaskId('missing-session'))?.structuredOutput, isNull);
    final failure = (await eventService.listForTask('missing-session'))
        .singleWhere((event) => event.kind.name == 'structuredOutputValidationFailed');
    expect(failure.details['failureReason'], 'missing_provider_session');
  });

  for (final continuity in [true, false]) {
    test('non-durable finalizer requires live session continuity ($continuity)', () async {
      harness = FakeAgentHarness(supportsOutputSchemaConstraint: true, supportsSessionContinuity: continuity);
      await createStep('live-finalizer', structuredSchema: _summaryEnvelopeSchema);
      await executor.pollOnce();
      await harness.turnInvoked.timeout(const Duration(seconds: 3));
      final requestedDurableSession = harness.lastRequestProviderSessionResume;
      final sessionId = harness.lastSessionId;
      harness.emit(DeltaEvent('Work completed'));
      harness.completeSuccess(const TurnResult());
      final finalizerInvoked = await Future.any([
        harness.turnInvoked.then((_) => true),
        executor.drain().then((_) => false),
      ]);
      if (finalizerInvoked) {
        expect(harness.lastSessionId, sessionId);
        expect(harness.lastProviderSessionId, isNull);
        expect(harness.lastRequestProviderSessionResume, isFalse);
        harness.emit(DeltaEvent(jsonEncode(_finalizerEnvelopeOutput)));
        harness.completeSuccess(const TurnResult());
      }
      await executor.drain();

      expect(requestedDurableSession, isFalse);
      expect(finalizerInvoked, continuity);
      expect((await context.tasks.get('live-finalizer'))?.status, continuity ? TaskStatus.review : TaskStatus.failed);
    });
  }

  test('non-durable workflow refuses an explicit persisted provider session', () async {
    harness = FakeAgentHarness(supportsOutputSchemaConstraint: true, supportsSessionContinuity: true);
    await createStep('unsupported-resume', structuredSchema: _summaryEnvelopeSchema, providerSessionId: 'persisted');
    await executor.pollOnce();
    final invoked = await Future.any([harness.turnInvoked.then((_) => true), executor.drain().then((_) => false)]);
    if (invoked) {
      harness.completeSuccess(const TurnResult(stopReason: 'error', error: 'Unexpected provider call'));
    }
    await executor.drain();
    expect(invoked, isFalse);
    expect((await context.tasks.get('unsupported-resume'))?.status, TaskStatus.failed);
  });

  test('one same-session re-ask recovers a missing envelope', () async {
    await createStep('finalizer-reask', structuredSchema: _summaryEnvelopeSchema);
    await drive(
      [
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        TurnResult(
          providerSessionId: 'provider-session',
          providerInput: ProviderTurnInput.fresh,
          structuredOutput: _finalizerEnvelopeOutput,
        ),
      ],
      replies: const ['Working', 'No envelope'],
    );

    expect(harness.turnCallCount, 3);
    final stored = (await context.workflowStepExecutions.getByTaskId('finalizer-reask'))?.structuredOutput;
    expect(stored?[executionEnvelopeMarkerKey], executionEnvelopeVersion);
    expect((stored?['outputs'] as Map?)?['summary'], 'final');
  });

  test('two empty finalizer turns fail with missing_envelope', () async {
    final factory = HarnessFactory()
      ..register(
        'claude',
        (_) => FakeAgentHarness(supportsStructuredOutput: true, supportsProviderSessionResume: true),
      );
    final eventService = await useEventRecorder(harnessFactory: factory);
    await createStep('missing-envelope', structuredSchema: _summaryEnvelopeSchema);
    await drive(
      const [
        TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
      ],
      replies: const ['Working'],
    );

    expect((await context.tasks.get('missing-envelope'))?.status, TaskStatus.failed);
    final failure = (await eventService.listForTask('missing-envelope'))
        .singleWhere((event) => event.kind.name == 'structuredOutputValidationFailed');
    expect(failure.details['failureReason'], 'missing_envelope');
  });

  test('malformed finalizer envelope fails closed and is not stamped', () async {
    final factory = HarnessFactory()
      ..register(
        'claude',
        (_) => FakeAgentHarness(supportsStructuredOutput: true, supportsProviderSessionResume: true),
      );
    final eventService = await useEventRecorder(harnessFactory: factory);
    await createStep('malformed-envelope', structuredSchema: _summaryEnvelopeSchema);
    await drive(
      [
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        const TurnResult(
          providerSessionId: 'provider-session',
          providerInput: ProviderTurnInput.fresh,
          structuredOutput: {
            'outputs': <String, dynamic>{},
            'step_outcome': {'outcome': 'succeeded', 'reason': 'ok'},
          },
        ),
      ],
      replies: const ['Working'],
    );

    expect((await context.tasks.get('malformed-envelope'))?.status, TaskStatus.failed);
    expect((await context.workflowStepExecutions.getByTaskId('malformed-envelope'))?.structuredOutput, isNull);
    final failure = (await eventService.listForTask('malformed-envelope'))
        .singleWhere((event) => event.kind.name == 'structuredOutputValidationFailed');
    expect(failure.details['failureReason'], 'malformed_envelope');
  });

  test('an envelope carried in the reply body is read and validated', () async {
    await createStep('body-envelope', structuredSchema: _summaryEnvelopeSchema);
    const envelope = '{"outputs":{"summary":"did the work"},"step_outcome":{"outcome":"succeeded","reason":"ok"}}';
    await drive(
      [
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
      ],
      replies: const ['Working', envelope],
    );

    expect((await context.tasks.get('body-envelope'))?.status, TaskStatus.review);
    final stored = (await context.workflowStepExecutions.getByTaskId('body-envelope'))?.structuredOutput;
    expect(stored, isNotNull);
    expect((stored!['outputs'] as Map)['summary'], 'did the work');
  });

  test('a constraint-only provider receives the finalizer schema and the body is read as the envelope', () async {
    harness = FakeAgentHarness(supportsOutputSchemaConstraint: true, supportsProviderSessionResume: true);
    await createStep('constraint-only', structuredSchema: _summaryEnvelopeSchema);
    const envelope = '{"outputs":{"summary":"constrained"},"step_outcome":{"outcome":"succeeded","reason":"ok"}}';
    await drive(
      [
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
      ],
      replies: const ['Working', envelope],
    );

    expect((await context.tasks.get('constraint-only'))?.status, TaskStatus.review);
    expect(harness.lastOutputSchema, _summaryEnvelopeSchema);
    final stored = (await context.workflowStepExecutions.getByTaskId('constraint-only'))?.structuredOutput;
    expect(stored, isNotNull);
    expect((stored!['outputs'] as Map)['summary'], 'constrained');
  });

  test('a prose reply body re-asks with the parser message and records unparsable_envelope', () async {
    final eventService = await useEventRecorder();
    await createStep('prose-body', structuredSchema: _summaryEnvelopeSchema);
    await drive(
      [
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
      ],
      replies: const ['Working', 'I finished the step.', 'Still prose.'],
    );

    expect((await context.tasks.get('prose-body'))?.status, TaskStatus.failed);
    // Bracket hints apply only to JSON-shaped replies; prose uses the parser message.
    final reAsk = await _lastUserMessage(context, 'prose-body');
    expect(reAsk, contains('not the required JSON envelope: Unexpected character.'));
    expect(reAsk, isNot(contains('is not closed')));
    expect(reAsk, contains('Parser: Unexpected character (at character offset 0).'));
    final failure = (await eventService.listForTask('prose-body'))
        .singleWhere((event) => event.kind.name == 'structuredOutputValidationFailed');
    expect(failure.details['failureReason'], 'unparsable_envelope: Unexpected character (at character offset 0)');
  });

  test('a diagnostic first rejection outranks an empty second reply', () async {
    final eventService = await useEventRecorder();
    await createStep('unclosed-then-empty', structuredSchema: _summaryEnvelopeSchema);
    await drive(
      const [
        TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
      ],
      replies: const ['Working', _unclosedIncidentEnvelope],
    );

    expect((await context.tasks.get('unclosed-then-empty'))?.status, TaskStatus.failed);
    final failure = (await eventService.listForTask('unclosed-then-empty'))
        .singleWhere((event) => event.kind.name == 'structuredOutputValidationFailed');
    expect(failure.details['failureReason'], startsWith('unparsable_envelope:'));
  });

  test('a prose reply with a stray brace gets no unclosed-container hint', () async {
    await useEventRecorder();
    await createStep('prose-stray-brace', structuredSchema: _summaryEnvelopeSchema);
    await drive(
      [
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
      ],
      replies: const ['Working', 'I have finished the review. Note: {important', 'Still prose.'],
    );

    final reAsk = await _lastUserMessage(context, 'prose-stray-brace');
    expect(reAsk, isNot(contains('is not closed')));
    expect(reAsk, contains('Parser:'));
  });

  test('two not-object replies record unparsable_envelope with no parser line', () async {
    final eventService = await useEventRecorder();
    await createStep('not-object-twice', structuredSchema: _summaryEnvelopeSchema);
    await drive(
      const [
        TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
      ],
      replies: const ['Working', '[]', '[]'],
    );

    expect((await context.tasks.get('not-object-twice'))?.status, TaskStatus.failed);
    final reAsk = await _lastUserMessage(context, 'not-object-twice');
    expect(reAsk, contains('not the required JSON envelope: it parsed as JSON but is not the envelope object.'));
    expect(reAsk, isNot(contains('Parser:')));
    final failure = (await eventService.listForTask('not-object-twice'))
        .singleWhere((event) => event.kind.name == 'structuredOutputValidationFailed');
    expect(failure.details['failureReason'], 'unparsable_envelope: reply is not the envelope object');
  });

  test('an unclosed envelope re-asks with the unclosed-container hint, offset and excerpt', () async {
    await createStep('unclosed-envelope', structuredSchema: _summaryEnvelopeSchema);
    await drive(
      [
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
      ],
      replies: const [
        'Working',
        _unclosedIncidentEnvelope,
        '{"outputs":{"summary":"final"},"step_outcome":{"outcome":"succeeded","reason":"ok"}}',
      ],
    );

    final reAsk = await _lastUserMessage(context, 'unclosed-envelope');
    expect(reAsk, contains('not the required JSON envelope: the JSON object is not closed: 1 unclosed `{`/`[`.'));
    expect(reAsk, contains('Parser: Unexpected end of input (at character offset 597).'));
    expect(
      reAsk,
      endsWith(
        'Your previous response near that point:\n'
        '```\n'
        '…":"Needs Significant Rework"},"step_outcome":{"outcome":"succeeded","reason":"The document review report '
        'was written."}}\n'
        '```\n'
        'Output ONLY the JSON object now.',
      ),
    );
    expect((await context.tasks.get('unclosed-envelope'))?.status, TaskStatus.review);
    final stored = (await context.workflowStepExecutions.getByTaskId('unclosed-envelope'))?.structuredOutput;
    expect((stored?['outputs'] as Map?)?['summary'], 'final');
  });

  test('two unclosed envelopes record unparsable_envelope carrying the parser message', () async {
    final eventService = await useEventRecorder();
    await createStep('unclosed-twice', structuredSchema: _summaryEnvelopeSchema);
    await drive(
      [
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
      ],
      replies: const ['Working', _unclosedIncidentEnvelope, _unclosedIncidentEnvelope],
    );

    expect((await context.tasks.get('unclosed-twice'))?.status, TaskStatus.failed);
    final failure = (await eventService.listForTask('unclosed-twice'))
        .singleWhere((event) => event.kind.name == 'structuredOutputValidationFailed');
    expect(failure.details['failureReason'], 'unparsable_envelope: Unexpected end of input (at character offset 597)');
  });

  test('a reply body carrying a schema-violating object records malformed_envelope', () async {
    final eventService = await useEventRecorder();
    await createStep('body-malformed', structuredSchema: _summaryEnvelopeSchema);
    await drive(
      [
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
        const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
      ],
      replies: const ['Working', '{"outputs":{},"step_outcome":{"outcome":"succeeded","reason":"ok"}}'],
    );

    expect((await context.tasks.get('body-malformed'))?.status, TaskStatus.failed);
    final failure = (await eventService.listForTask('body-malformed'))
        .singleWhere((event) => event.kind.name == 'structuredOutputValidationFailed');
    expect(failure.details['failureReason'], 'malformed_envelope');
  });

  for (final (severity, accepted) in [('low', true), ('blocker', false)]) {
    test(
      'a verdict finding with severity "$severity" is ${accepted ? 'accepted' : 'rejected as malformed_envelope'}',
      () async {
        final eventService = await useEventRecorder();
        final verdictEnvelope = <String, dynamic>{
          ..._summaryEnvelopeSchema,
          'properties': {
            ...(_summaryEnvelopeSchema['properties'] as Map<String, dynamic>),
            'outputs': {
              'type': 'object',
              'additionalProperties': false,
              'required': ['verdict'],
              'properties': {'verdict': verdictPreset.schema},
            },
          },
        };
        Map<String, dynamic> envelopeWith(String severity) => {
          'outputs': {
            'verdict': {
              'pass': true,
              'findings_count': 1,
              'findings': [
                {'severity': severity, 'location': 'lib/a.dart:1', 'description': 'd'},
              ],
              'summary': 's',
            },
          },
          'step_outcome': {'outcome': 'succeeded', 'reason': 'ok'},
        };
        await createStep('verdict-$severity', structuredSchema: verdictEnvelope);
        await drive(
          [
            const TurnResult(providerSessionId: 'provider-session', providerInput: ProviderTurnInput.fresh),
            TurnResult(
              providerSessionId: 'provider-session',
              providerInput: ProviderTurnInput.fresh,
              structuredOutput: envelopeWith(severity),
            ),
          ],
          replies: const ['Working'],
        );

        final status = (await context.tasks.get('verdict-$severity'))?.status;
        final failures = (await eventService.listForTask('verdict-$severity'))
            .where((event) => event.kind.name == 'structuredOutputValidationFailed');
        if (accepted) {
          expect(status, TaskStatus.review);
          expect(failures, isEmpty);
        } else {
          expect(status, TaskStatus.failed);
          expect(failures.single.details['failureReason'], 'malformed_envelope');
        }
      },
    );
  }

  test('worker construction receives step artifacts once and capacity is released', () async {
    final artifactsDir = '${context.tempDir.path}/step-artifacts';
    await createStep(
      'worker-boundary',
      configJson: {
        WorkflowTaskConfig.stepArtifactsEnv: {'DARTCLAW_STEP_ARTIFACTS_DIR': artifactsDir},
      },
    );
    await drive(const [TurnResult()], replies: const ['done']);

    expect(workerRequests, hasLength(1));
    expect(workerRequests.single.artifactsDir, artifactsDir);
    expect(workerRequests.single.spawnEnvironment?['DARTCLAW_STEP_ARTIFACTS_DIR'], artifactsDir);
    expect(executions.snapshot.providers['claude']?.effective, 1);
  });

  test('a second workflow step gets its own worker rather than the first step artifacts worker', () async {
    // A workflow worker is constructed around one task's artifacts dir and spawn environment, so reusing it for the
    // next task would hand that task the previous step's inputs.
    final firstArtifacts = '${context.tempDir.path}/first-step-artifacts';
    final secondArtifacts = '${context.tempDir.path}/second-step-artifacts';
    await createStep(
      'worker-first',
      configJson: {
        WorkflowTaskConfig.stepArtifactsEnv: {'DARTCLAW_STEP_ARTIFACTS_DIR': firstArtifacts},
      },
    );
    await drive(const [TurnResult()], replies: const ['first done']);

    expect(executions.snapshot.providers['claude']?.active, 0);
    expect(executions.snapshot.providers['claude']?.effective, 1);

    await createStep(
      'worker-second',
      configJson: {
        WorkflowTaskConfig.stepArtifactsEnv: {'DARTCLAW_STEP_ARTIFACTS_DIR': secondArtifacts},
      },
    );
    await drive(const [TurnResult()], replies: const ['second done']);

    expect(workerRequests, hasLength(2));
    expect(workerRequests.map((request) => request.artifactsDir), [firstArtifacts, secondArtifacts]);
    expect(workerRequests.map((request) => request.spawnEnvironment?['DARTCLAW_STEP_ARTIFACTS_DIR']), [
      firstArtifacts,
      secondArtifacts,
    ]);
    expect(executions.snapshot.providers['claude']?.cached, 0);
    expect(executions.snapshot.providers['claude']?.active, 0);
    expect(executions.snapshot.providers['claude']?.effective, 1);
  });
}

final class _PausingUserMessageService extends MessageService {
  new({required super.baseDir});

  var _userInsertCount = 0;
  int? _pauseAt;
  Completer<void>? _paused;
  Completer<void>? _resume;

  Future<void> get paused => _paused!.future;

  void pauseOnUserInsert(int index) {
    _pauseAt = index;
    _paused = Completer<void>();
    _resume = Completer<void>();
  }

  void resume() => _resume!.complete();

  @override
  Future<Message> insertMessage({
    required String sessionId,
    required String role,
    required String content,
    String? metadata,
  }) async {
    if (role == 'user') {
      _userInsertCount++;
      if (_userInsertCount == _pauseAt) {
        _paused!.complete();
        await _resume!.future;
      }
    }
    return super.insertMessage(sessionId: sessionId, role: role, content: content, metadata: metadata);
  }
}

final class _FailingAccountingKv extends KvService {
  new({required super.filePath});

  int writeCount = 0;
  int? failWriteNumber;

  @override
  Future<void> set(String key, String value) {
    if (key.startsWith('session_cost:')) {
      writeCount++;
      if (writeCount == failWriteNumber) throw StateError('injected final accounting failure');
    }
    return super.set(key, value);
  }
}

final class _FailingReceiptRepository extends InMemoryWorkflowStepExecutionRepository {
  @override
  Future<void> update(WorkflowStepExecution execution) {
    if (execution.stepTokenBreakdownJson != null) throw StateError('injected receipt write failure');
    return super.update(execution);
  }
}
