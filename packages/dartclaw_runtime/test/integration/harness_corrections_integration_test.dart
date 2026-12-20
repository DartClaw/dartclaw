import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/src/turn_manager.dart' show TurnManager;
import 'package:dartclaw_runtime/src/turn_runner.dart' show TurnRunner;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeAgentHarness;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' as wf;
import 'package:test/test.dart';

import '../task/task_executor_test_support.dart';

final class _OneFailedLedgerWrite extends KvService {
  new({required super.filePath}) {
    _backend = KvService(filePath: filePath);
  }

  late KvService _backend;

  int writes = 0;
  int? failAt;

  @override
  Future<String?> get(String key) => _backend.get(key);

  @override
  Future<void> set(String key, String value) {
    if (key.startsWith('session_cost:') && ++writes == failAt) {
      throw StateError('injected final accounting failure');
    }
    return _backend.set(key, value);
  }

  Future<void> reopen() async {
    await _backend.dispose();
    _backend = KvService(filePath: filePath);
  }

  @override
  Future<void> dispose() async {
    await _backend.dispose();
    await super.dispose();
  }
}

void main() {
  test(
    'a failed T2 ledger write stays incomplete through file-backed reopen and never charges catch-up to T3',
    () async {
      final harness = FakeAgentHarness(supportsProviderSessionResume: true, supportsStructuredOutput: true);
      final context = WorkflowTaskExecutorTestContext(harness);
      await context.setUp();
      final kvPath = context.kvService.filePath;
      await context.kvService.dispose();
      final kv = _OneFailedLedgerWrite(filePath: kvPath);
      context.kvService = kv;
      final primary = context.turns.executions.primary!;
      final coordinator = ExecutionCoordinator(
        providerCapacities: const {'claude': 1},
        primary: primary,
        admitExecution: (request) => primary.admitTurn(request.sessionId, isHumanInput: request.isHumanInput),
        releaseAdmission: primary.releaseAdmission,
        createWorker: (request) async => TurnRunner(
          turnLimits: const TurnLimitsConfig.defaults(),
          harness: harness,
          messages: context.messages,
          behavior: BehaviorFileService(workspaceDir: context.workspaceDir),
          sessions: context.sessions,
          kv: context.kvService,
          providerId: request.providerId,
          executionPolicy: request.policy,
        ),
      );
      final executor = context.buildExecutor(
        turnManager: TurnManager.fromCoordinator(
          turnLimits: const TurnLimitsConfig.defaults(),
          coordinator: coordinator,
        ),
      );
      context.executor = executor;
      addTearDown(() async {
        await executor.stop();
        await coordinator.dispose();
        await context.tearDown();
      });
      await context.tasks.create(
        id: 'accounting-gap',
        title: 'Workflow step',
        description: 'Continue after a failed ledger write',
        autoStart: true,
        agentExecutionId: 'ae-accounting-gap',
        workflowRunId: 'wf-accounting-gap',
        provider: 'claude',
        configJson: const {'needsWorktree': false},
      );
      await context.seedWorkflowExecution(
        'accounting-gap',
        workflowRunId: 'wf-accounting-gap',
        followUpPrompts: const ['T2', 'T3'],
        structuredSchema: const {
          'type': 'object',
          'required': ['outputs'],
          'properties': {
            'outputs': {'type': 'object'},
          },
        },
      );

      final mainSession = await context.sessions.createSession(type: SessionType.main);
      await kv.set(
        'session_cost:${mainSession.id}',
        jsonEncode({'total_tokens': 7, 'input_tokens': 7, 'token_usage_complete': true}),
      );
      final mainBefore = await kv.get('session_cost:${mainSession.id}');

      TurnResult snapshot(
        int root,
        int delegated,
        int turnOutput, {
        required ProviderTurnInput input,
        Map<String, dynamic>? structuredOutput,
      }) => TurnResult(
        finalText: 'Completed workflow turn',
        providerSessionId: 'native-1',
        providerInput: input,
        structuredOutput: structuredOutput,
        outputTokens: turnOutput,
        claudeUsageSnapshot: ClaudeUsageSnapshot(
          nativeSessionId: 'native-1',
          models: {
            'root': ClaudeModelUsage(input: 0, output: root, cacheRead: 0, cacheWrite: 0),
            'delegate': ClaudeModelUsage(input: 0, output: delegated, cacheRead: 0, cacheWrite: 0),
          },
          totalCostUsd: (root + delegated) / 1000,
        ),
      );

      expect(await executor.pollOnce(), isTrue);
      final running = executor.drain();
      Future<void> waitForDispatch(String phase) async {
        final invoked = await Future.any([harness.turnInvoked.then((_) => true), running.then((_) => false)]);
        expect(invoked, isTrue, reason: 'Workflow settled before dispatching $phase');
      }

      await waitForDispatch('T1');
      expect(harness.lastRequestProviderSessionResume, isTrue);
      expect(harness.lastProviderSessionId, isNull);
      final task = (await context.tasks.get('accounting-gap'))!;
      final sessionId = task.sessionId!;
      final ledgerKey = 'session_cost:$sessionId';
      Future<Map<String, dynamic>> ledger() async => jsonDecode((await kv.get(ledgerKey))!) as Map<String, dynamic>;
      harness.completeSuccess(snapshot(80, 20, 80, input: .fresh));

      await waitForDispatch('T2');
      expect(harness.lastProviderSessionId, 'native-1');
      final beforeT2 = await ledger();
      expect(beforeT2['output_tokens'], 100);
      expect(beforeT2['token_usage_complete'], isTrue);
      final t1Id = beforeT2['last_accounted_turn_id'];
      expect(t1Id, isNotNull);
      expect(beforeT2['pending_accounting_turn_id'], allOf(isNotNull, isNot(t1Id)));
      kv.failAt = kv.writes + 1;
      harness.completeSuccess(snapshot(100, 30, 20, input: .resumed));

      await waitForDispatch('T3');
      expect(harness.lastProviderSessionId, 'native-1');
      final afterT2 = (await context.workflowStepExecutions.getByTaskId('accounting-gap'))!.stepTokenBreakdown!;
      expect(afterT2['outputTokens'], 130);
      expect(afterT2['tokenUsageComplete'], isFalse);
      expect(afterT2['turnId'], beforeT2['pending_accounting_turn_id']);
      final staleLedger = await ledger();
      expect(staleLedger['output_tokens'], 100);
      expect(staleLedger['last_accounted_turn_id'], t1Id);
      expect(staleLedger['pending_accounting_turn_id'], isNotNull);
      expect(staleLedger['pending_accounting_turn_id'], isNot(afterT2['turnId']));
      expect(await kv.get('session_cost:${mainSession.id}'), mainBefore);

      await kv.reopen();
      expect(await ledger(), staleLedger);

      final definition = wf.WorkflowDefinition(
        name: 'capped-correction',
        description: 'Check current accounting before another unit',
        maxTokens: 200,
        steps: const [
          wf.WorkflowStep(
            id: 'work',
            name: 'Work',
            prompts: ['work'],
            onError: wf.OnErrorPolicy.continueWorkflow,
            onFailure: wf.OnFailurePolicy.continueWorkflow,
          ),
          wf.WorkflowStep(id: 'independent', name: 'Independent', prompts: ['later']),
        ],
      );
      final seededRun = (await context.workflowRuns.getById('wf-accounting-gap'))!;
      final run = seededRun.copyWith(
        definitionName: definition.name,
        definitionJson: definition.toJson(),
        currentStepIndex: 1,
        contextJson: const {
          '_accounting.pendingTaskId': 'accounting-gap',
          '_accounting.pendingStepId': 'work',
          '_accounting.pendingTaskSucceeded': true,
        },
      );
      await context.workflowRuns.update(run);
      final workflowExecutor = wf.WorkflowExecutor(
        executionContext: wf.StepExecutionContext(
          taskService: context.tasks,
          eventBus: EventBus(),
          kvService: kv,
          repository: context.workflowRuns,
          gateEvaluator: wf.GateEvaluator(),
          contextExtractor: wf.ContextExtractor(
            taskService: context.tasks,
            messageService: context.messages,
            dataDir: context.tempDir.path,
            workflowStepExecutionRepository: context.workflowStepExecutions,
          ),
          workflowStepExecutionRepository: context.workflowStepExecutions,
        ),
        dataDir: context.tempDir.path,
      );
      await workflowExecutor.execute(run, definition, wf.WorkflowContext.fromJson(run.contextJson));
      final stoppedRun = (await context.workflowRuns.getById(run.id))!;
      expect(stoppedRun.status, WorkflowRunStatus.failed);
      expect(stoppedRun.errorMessage, contains('accounting unavailable'));
      expect((stoppedRun.contextJson['data'] as Map)['work.tokenCount'], isNull);
      expect((stoppedRun.contextJson['data'] as Map)['independent.status'], isNull);
      final retryRun = stoppedRun.copyWith(status: WorkflowRunStatus.running);
      await context.workflowRuns.update(retryRun);
      await workflowExecutor.execute(retryRun, definition, wf.WorkflowContext.fromJson(retryRun.contextJson));
      expect((await context.workflowRuns.getById(run.id))!.status, WorkflowRunStatus.failed);
      expect(harness.turnCallCount, 3, reason: 'policy continuation cannot launch independent work');

      harness.completeSuccess(snapshot(125, 45, 25, input: .resumed));
      await waitForDispatch('finalization');
      expect(harness.lastProviderSessionId, 'native-1');
      final afterT3 = (await context.workflowStepExecutions.getByTaskId('accounting-gap'))!.stepTokenBreakdown!;
      final ledgerT3 = await ledger();
      expect(afterT3['outputTokens'], 155);
      expect(afterT3['tokenUsageComplete'], isFalse);
      expect(ledgerT3['output_tokens'], 125);
      expect(ledgerT3['token_usage_complete'], isFalse);
      harness.completeSuccess(
        snapshot(135, 45, 10, input: .resumed, structuredOutput: const {'outputs': <String, Object>{}}),
      );
      await running;
      final finalReceipt = (await context.workflowStepExecutions.getByTaskId('accounting-gap'))!.stepTokenBreakdown!;
      final finalLedger = await ledger();
      expect(finalReceipt['outputTokens'], 165);
      expect(finalReceipt['tokenUsageComplete'], isFalse);
      expect(finalLedger['output_tokens'], 135);
      expect(finalLedger['token_usage_complete'], isFalse);
      expect((await context.tasks.get('accounting-gap'))?.status, TaskStatus.review);
      expect(await kv.get('session_cost:${mainSession.id}'), mainBefore);
      expect(harness.turnCallCount, 4);
      await context.tasks.transition('accounting-gap', TaskStatus.accepted, trigger: 'test');

      await context.tasks.create(
        id: 'pending-marker-fault',
        title: 'Next workflow step',
        description: 'Must not reach the provider',
        autoStart: true,
        agentExecutionId: 'ae-pending-marker-fault',
        workflowRunId: 'wf-pending-marker-fault',
        provider: 'claude',
        configJson: const {'needsWorktree': false},
      );
      await context.seedWorkflowExecution('pending-marker-fault', workflowRunId: 'wf-pending-marker-fault');
      kv.failAt = kv.writes + 1;
      await executor.pollOnce();
      await executor.drain();
      expect((await context.tasks.get('pending-marker-fault'))?.status, TaskStatus.failed);
      expect(harness.turnCallCount, 4, reason: 'a failed pending marker must refuse provider dispatch');
    },
  );
}
