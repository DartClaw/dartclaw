import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/task/step_turn_runner.dart';
import 'package:dartclaw_runtime/src/task/task_budget_policy.dart';
import 'package:dartclaw_runtime/src/task/task_service.dart';
import 'package:dartclaw_runtime/src/task/workflow_one_shot_runner.dart';
import 'package:dartclaw_runtime/src/task/workflow_turn_history.dart';
import 'package:dartclaw_runtime/src/turn_runner.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeGuard;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowTaskConfig;
import 'package:test/test.dart';

import '../conversation/provider_continuity_fixture.dart';

void main() {
  for (final provider in ['claude', 'codex']) {
    test('preserves workflow continuity without replay or wider grants on $provider', () async {
      final fixture = await _WorkflowConversation.open(provider);
      final claude = provider == 'claude' ? ContinuityClaudeWire(fixture.root) : null;
      final codex = provider == 'codex' ? ContinuityCodexWire(fixture.root) : null;
      AgentHarness harness() => claude?.harness() ?? codex!.harness();
      Future<({TurnOutcome outcome, String text, List<Map<String, dynamic>> blocks})> drive(
        Future<TurnOutcome> turn,
        String answer,
      ) => claude != null ? claude.drive(turn, answer) : codex!.drive(turn, answer);

      const grants = ['file_read'];
      final root = await fixture.step('root');
      Future<List<Map<String, dynamic>>> entry(String turnId) => WorkflowTurnHistory(
        messages: fixture.messages,
        runId: root.workflowRunId,
        allowedTools: grants,
        readOnly: false,
      ).admit(fixture.sessionId, 'initial workflow request', turnId: turnId);
      final work = await drive(
        fixture
            .runner(harness())
            .runStepTurn(
              sessionId: fixture.sessionId,
              admit: entry,
              directory: fixture.root.path,
              taskId: root.id,
              allowedTools: grants,
              requestProviderSessionResume: true,
            ),
        'initial workflow answer',
      );
      expect(work.outcome.status, TurnStatus.completed);
      final handle = work.outcome.providerSessionId!;
      await WorkflowTaskConfig.writeProviderSessionId(root, fixture.steps, handle);

      // Reopen both the workflow checkpoint and the original conversation before continuing.
      await fixture.reopenExecution();
      expect((await fixture.steps.getByTaskId(root.id))?.providerSessionId, handle);
      final next = await fixture.step('next', resume: handle);
      final resumed = await drive(
        fixture.execute(next, harness(), 'next workflow request', grants),
        'next workflow answer',
      );
      expect(resumed.outcome.status, TurnStatus.completed);
      expect(resumed.text, 'next workflow request');
      expect((await fixture.steps.getByTaskId(next.id))?.providerSessionId, handle);
      if (claude != null) {
        expect(claude.arguments.last, containsAllInOrder(['--resume', handle]));
      } else {
        expect(codex!.resumed, [handle]);
      }

      final altered = await fixture.step('different-grant', resume: handle);
      final rejected = fixture.execute(altered, harness(), 'forbidden follow-up', const []);
      final denied = claude != null ? await rejected : (await drive(rejected, 'unused')).outcome;
      expect(denied.status, TurnStatus.failed);
      expect(denied.errorMessage, contains('resume'));
      expect(denied.providerSessionId, isNull);
      expect(claude?.requests.length ?? codex!.inputs.length, 2);

      final cold = await fixture.step('cold');
      final rebuilt = await drive(fixture.execute(cold, harness(), 'ordinary follow-up', grants), 'done');
      expect(rebuilt.outcome.status, TurnStatus.completed);
      expect(rebuilt.text, contains('[assistant]: initial workflow answer'));
      expect(rebuilt.text, contains('[assistant]: next workflow answer'));
      expect(rebuilt.text, isNot(contains('forbidden follow-up')));
      expect(rebuilt.text, endsWith('ordinary follow-up'));
      expect((await fixture.steps.getByTaskId(cold.id))?.providerSessionId, isNull);

      final blockedTask = await fixture.step('blocked');
      Future<List<Map<String, dynamic>>> blockedEntry(String turnId) => WorkflowTurnHistory(
        messages: fixture.messages,
        runId: blockedTask.workflowRunId,
        allowedTools: grants,
        readOnly: false,
      ).admit(fixture.sessionId, 'blocked work request', turnId: turnId);
      final blocked = await drive(
        fixture
            .runner(
              harness(),
              guards: GuardChain(
                guards: [
                  FakeGuard(
                    name: 'outbound',
                    evaluator: (context) => context.hookPoint == 'beforeAgentSend'
                        ? GuardVerdict.block('test refusal')
                        : GuardVerdict.pass(),
                  ),
                ],
              ),
            )
            .runStepTurn(
              sessionId: fixture.sessionId,
              admit: blockedEntry,
              directory: fixture.root.path,
              taskId: blockedTask.id,
              allowedTools: grants,
              requestProviderSessionResume: true,
            ),
        'blocked workflow answer',
      );
      expect(blocked.outcome.status, TurnStatus.failed);
      expect(blocked.outcome.providerSessionId, isNull);
      expect((await fixture.steps.getByTaskId(blockedTask.id))?.providerSessionId, isNull);
    });
  }
}

final class _WorkflowConversation {
  final Directory root;
  final String provider;
  final MessageService messages;
  final String sessionId;
  FileExecutionStore _store;
  late FileWorkflowStepExecutionRepository steps;
  late TaskService _tasks;

  new(this.root, this.provider, this.messages, this.sessionId, this._store) {
    _bindRepositories();
  }

  static Future<_WorkflowConversation> open(String provider) async {
    final root = Directory.systemTemp.createTempSync('dartclaw_workflow_continuity_');
    final baseDir = '${root.path}/sessions';
    final sessions = SessionService(baseDir: baseDir);
    final messages = MessageService(baseDir: baseDir);
    final session = await sessions.createSession(type: SessionType.task, provider: provider);
    final store = await FileExecutionStore.open('${root.path}/work.json');
    await FileAgentExecutionRepository(store)
        .create(AgentExecution(id: 'execution', provider: provider, workspaceDir: root.path));
    final fixture = _WorkflowConversation(root, provider, messages, session.id, store);
    addTearDown(() async {
      await fixture._tasks.dispose();
      await fixture._store.close();
      await messages.dispose();
      await root.delete(recursive: true);
    });
    return fixture;
  }

  void _bindRepositories() {
    steps = FileWorkflowStepExecutionRepository(_store);
    _tasks = TaskService(FileTaskRepository(_store));
  }

  Future<void> reopenExecution() async {
    await _tasks.dispose();
    await _store.close();
    _store = await FileExecutionStore.open('${root.path}/work.json');
    _bindRepositories();
  }

  Future<Task> step(String id, {String? resume}) async {
    final task = Task(
      id: id,
      title: id,
      description: 'Exercise workflow continuation.',
      status: TaskStatus.running,
      sessionId: sessionId,
      agentExecutionId: 'execution',
      workflowRunId: 'workflow',
      provider: provider,
      createdAt: DateTime.utc(2026, 12, 15),
    );
    await FileTaskRepository(_store).insert(task);
    await steps.create(
      WorkflowStepExecution(
        taskId: id,
        agentExecutionId: 'execution',
        workflowRunId: 'workflow',
        stepIndex: 0,
        stepId: id,
        providerSessionId: resume,
      ),
    );
    return (await _tasks.get(id))!.copyWith(workflowStepExecution: await steps.getByTaskId(id));
  }

  StepTurnRunner runner(AgentHarness harness, {GuardChain? guards}) {
    addTearDown(harness.dispose);
    final turns = TurnRunner(
      harness: harness,
      messages: messages,
      sessions: SessionService(baseDir: messages.baseDir),
      behavior: BehaviorFileService(workspaceDir: root.path, personalMemoryEnabled: false),
      turnLimits: const TurnLimitsConfig.defaults(),
      providerId: provider,
      guardChain: guards,
    );
    return StepTurnRunner(turns);
  }

  Future<TurnOutcome> execute(Task task, AgentHarness harness, String prompt, List<String> grants) async {
    if (harness is CodexHarness) await harness.start();
    final policy = TaskBudgetPolicy(
      tasks: _tasks,
      kv: null,
      budgetConfig: null,
      eventBus: null,
      dataDir: null,
      failTask: (_, {required errorSummary, required kind, required retryable}) async => fail(errorSummary),
    );
    return WorkflowOneShotRunner(
      workflowStepExecutionRepository: steps,
      messages: messages,
      budgetPolicy: policy,
      tasks: _tasks,
    ).execute(
      task,
      stepRunner: runner(harness),
      sessionId: sessionId,
      pendingMessage: prompt,
      provider: provider,
      workingDirectory: root.path,
      modelOverride: null,
      effortOverride: null,
      allowedTools: grants,
      readOnly: false,
    );
  }
}
