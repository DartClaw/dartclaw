// Behavioral approval step execution: needsInput hold, awaitingApproval
// transitions, approval-step lifecycle (zero tasks, timeout auto-cancel,
// prompt template resolution).
@Tags(['component'])
library;

import 'package:dartclaw_core/dartclaw_core.dart' show ReviewFeedbackResolution, ReviewResolverKind, RunOrigin;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:dartclaw_workflow/src/workflow/approval_step_runner.dart'
    show ApprovalStepDependencies, executeApprovalStep;
import 'package:dartclaw_workflow/src/workflow/workflow_gate_feedback.dart' show WorkflowGateFeedback;
import 'package:dartclaw_workflow/src/workflow/workflow_template_engine.dart' show WorkflowTemplateEngine;
import 'package:test/test.dart';

import 'package:dartclaw_testing/dartclaw_testing.dart' show RecordingReviewFeedbackRepository;
import 'package:dartclaw_workflow/testing.dart';

import 'workflow_executor_test_support.dart';
import 'workflow_service_test_support.dart' show WorkflowServiceTestHarness;

void main() {
  final h = WorkflowExecutorHarness();
  setUp(h.setUp);
  tearDown(h.tearDown);

  group('needsInput hold transitions to awaitingApproval', () {
    test('needsInput outcome advances currentStepIndex past held step and fires approval event', () async {
      final definition = h.makeDefinition(
        steps: [
          const WorkflowStep(id: 'step1', name: 'Step 1', prompts: ['Do step 1']),
          const WorkflowStep(id: 'step2', name: 'Step 2', prompts: ['Do step 2']),
        ],
      );

      final run = h.makeRun(definition);
      await h.repository.insert(run);
      final context = WorkflowContext();

      final approvalEvents = <WorkflowApprovalRequestedEvent>[];
      final evSub = h.eventBus.on<WorkflowApprovalRequestedEvent>().listen(approvalEvents.add);

      final sessionService = SessionService(baseDir: h.sessionsDir);
      int taskCount = 0;

      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        await Future<void>.delayed(Duration.zero);
        taskCount++;
        final task = await h.taskService.get(e.taskId);
        if (task == null) return;
        final session = await sessionService.createSession(type: SessionType.task);
        await h.taskService.updateFields(task.id, sessionId: session.id);
        await h.seedStepOutcome(task.id, outcome: 'needsInput', reason: 'ambiguous requirements');
        await h.completeTask(e.taskId);
      });

      await h.executor.execute(run, definition, context);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      await evSub.cancel();

      expect(taskCount, equals(1));

      final finalRun = await h.repository.getById('run-1');
      expect(finalRun?.status, equals(WorkflowRunStatus.awaitingApproval));
      expect(finalRun?.currentStepIndex, equals(1));
      expect(finalRun?.contextJson['_approval.pending.stepId'], equals('step1'));
      expect(finalRun?.contextJson['_approval.pending.stepIndex'], equals(0));
      expect(finalRun?.errorMessage, equals('ambiguous requirements'));

      expect(approvalEvents, hasLength(1));
      expect(approvalEvents.first.stepId, equals('step1'));
      expect(approvalEvents.first.message, equals('ambiguous requirements'));
    });

    test('onFailure: pause after failed outcome routes through the same awaitingApproval hold', () async {
      final definition = h.makeDefinition(
        steps: [
          const WorkflowStep(id: 'step1', name: 'Step 1', prompts: ['Do step 1'], onFailure: OnFailurePolicy.pause),
          const WorkflowStep(id: 'step2', name: 'Step 2', prompts: ['Do step 2']),
        ],
      );

      final run = h.makeRun(definition);
      await h.repository.insert(run);
      final context = WorkflowContext();

      final approvalEvents = <WorkflowApprovalRequestedEvent>[];
      final evSub = h.eventBus.on<WorkflowApprovalRequestedEvent>().listen(approvalEvents.add);
      final sessionService = SessionService(baseDir: h.sessionsDir);

      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        await Future<void>.delayed(Duration.zero);
        final task = await h.taskService.get(e.taskId);
        if (task == null) return;
        final session = await sessionService.createSession(type: SessionType.task);
        await h.taskService.updateFields(task.id, sessionId: session.id);
        await h.seedStepOutcome(task.id, outcome: 'failed', reason: 'guarded');
        await h.completeTask(e.taskId);
      });

      await h.executor.execute(run, definition, context);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      await evSub.cancel();

      final finalRun = await h.repository.getById('run-1');
      expect(finalRun?.status, equals(WorkflowRunStatus.awaitingApproval));
      expect(finalRun?.currentStepIndex, equals(1));
      expect(approvalEvents, hasLength(1));
      expect(approvalEvents.first.stepId, equals('step1'));
    });

    test('auto-on-stall advances needsInput outcomes with an audit record', () async {
      final definition = h.makeDefinition(
        steps: [
          const WorkflowStep(id: 'step1', name: 'Step 1', prompts: ['Do step 1']),
        ],
      );

      final run = h.makeRun(definition).copyWith(contextJson: {'_workflow.approvals': 'auto-on-stall'});
      await h.repository.insert(run);
      final context = WorkflowContext(data: {'_workflow.approvals': 'auto-on-stall'});

      final requestedEvents = <WorkflowApprovalRequestedEvent>[];
      final resolvedEvents = <WorkflowApprovalResolvedEvent>[];
      final requestSub = h.eventBus.on<WorkflowApprovalRequestedEvent>().listen(requestedEvents.add);
      final resolvedSub = h.eventBus.on<WorkflowApprovalResolvedEvent>().listen(resolvedEvents.add);

      final sessionService = SessionService(baseDir: h.sessionsDir);
      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        await Future<void>.delayed(Duration.zero);
        final task = await h.taskService.get(e.taskId);
        if (task == null) return;
        final session = await sessionService.createSession(type: SessionType.task);
        await h.taskService.updateFields(task.id, sessionId: session.id);
        await h.seedStepOutcome(task.id, outcome: 'needsInput', reason: 'all findings were notes');
        await h.completeTask(e.taskId);
      });

      await h.executor.execute(run, definition, context);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      await requestSub.cancel();
      await resolvedSub.cancel();

      final finalRun = await h.repository.getById('run-1');
      expect(finalRun?.status, equals(WorkflowRunStatus.completed));
      expect(finalRun?.contextJson['_approval.pending.stepId'], isNull);
      final data = finalRun?.contextJson['data'] as Map<String, dynamic>;
      final audit = data['_approval.auto_resolved.step1'] as Map<String, dynamic>;
      expect(audit['policy'], 'auto-on-stall');
      expect(audit['reason'], 'all findings were notes');
      expect(audit['source'], 'needsInput');
      expect(requestedEvents, isEmpty);
      expect(resolvedEvents, hasLength(1));
      expect(resolvedEvents.single.stepId, 'step1');
    });

    test('auto does not mask failed outcomes', () async {
      final definition = h.makeDefinition(
        steps: [
          const WorkflowStep(id: 'step1', name: 'Step 1', prompts: ['Do step 1']),
        ],
      );

      final run = h.makeRun(definition).copyWith(contextJson: {'_workflow.approvals': 'auto'});
      await h.repository.insert(run);
      final context = WorkflowContext(data: {'_workflow.approvals': 'auto'});

      final resolvedEvents = <WorkflowApprovalResolvedEvent>[];
      final resolvedSub = h.eventBus.on<WorkflowApprovalResolvedEvent>().listen(resolvedEvents.add);
      final sessionService = SessionService(baseDir: h.sessionsDir);
      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        await Future<void>.delayed(Duration.zero);
        final task = await h.taskService.get(e.taskId);
        if (task == null) return;
        final session = await sessionService.createSession(type: SessionType.task);
        await h.taskService.updateFields(task.id, sessionId: session.id);
        await h.seedStepOutcome(task.id, outcome: 'failed', reason: 'tool crashed');
        await h.completeTask(e.taskId);
      });

      await h.executor.execute(run, definition, context);
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      await resolvedSub.cancel();

      final finalRun = await h.repository.getById('run-1');
      expect(finalRun?.status, equals(WorkflowRunStatus.failed));
      expect(finalRun?.errorMessage, contains('tool crashed'));
      expect(resolvedEvents, isEmpty);
      expect(finalRun?.contextJson['data']?['_approval.auto_resolved.step1'], isNull);
    });
  });

  group('approval step execution', () {
    test('approval step pauses with zero task creation and zero token increment', () async {
      final definition = h.makeDefinition(
        steps: [
          const WorkflowStep(
            id: 'gate',
            name: 'Review Gate',
            taskType: WorkflowTaskType.approval,
            prompts: ['Please review'],
          ),
        ],
      );

      final run = h.makeRun(definition);
      await h.repository.insert(run);
      final context = WorkflowContext();

      final approvalEvents = <WorkflowApprovalRequestedEvent>[];
      final eventSub = h.eventBus.on<WorkflowApprovalRequestedEvent>().listen(approvalEvents.add);

      await h.executor.execute(run, definition, context);
      await Future<void>.delayed(Duration.zero);
      await eventSub.cancel();

      final finalRun = await h.repository.getById('run-1');
      expect(finalRun?.status, equals(WorkflowRunStatus.awaitingApproval));
      expect(finalRun?.totalTokens, equals(0));
      final allTasks = await h.taskService.list();
      expect(allTasks.where((t) => t.workflowRunId == 'run-1'), isEmpty);

      expect(context['gate.approval.status'], equals('pending'));
      expect(context['gate.approval.message'], equals('Please review'));
      expect(context['gate.approval.requested_at'], isNotNull);
      expect(context['gate.tokenCount'], equals(0));

      expect(approvalEvents, hasLength(1));
      expect(approvalEvents.first.stepId, equals('gate'));
      expect(approvalEvents.first.message, equals('Please review'));
    });

    test('auto-on-stall still pauses explicit approval steps', () async {
      final definition = h.makeDefinition(
        steps: [
          const WorkflowStep(
            id: 'gate',
            name: 'Review Gate',
            taskType: WorkflowTaskType.approval,
            prompts: ['Please review'],
          ),
        ],
      );

      final run = h.makeRun(definition).copyWith(contextJson: {'_workflow.approvals': 'auto-on-stall'});
      await h.repository.insert(run);
      final context = WorkflowContext(data: {'_workflow.approvals': 'auto-on-stall'});

      await h.executor.execute(run, definition, context);

      final finalRun = await h.repository.getById('run-1');
      expect(finalRun?.status, equals(WorkflowRunStatus.awaitingApproval));
      expect(context['gate.approval.status'], equals('pending'));
      expect(context['_approval.auto_resolved.gate'], isNull);
    });

    test('auto accepts explicit approval steps and records the resolution', () async {
      final definition = h.makeDefinition(
        steps: [
          const WorkflowStep(
            id: 'gate',
            name: 'Review Gate',
            taskType: WorkflowTaskType.approval,
            prompts: ['Please review'],
          ),
        ],
      );

      final run = h.makeRun(definition).copyWith(contextJson: {'_workflow.approvals': 'auto'});
      await h.repository.insert(run);
      final context = WorkflowContext(data: {'_workflow.approvals': 'auto'});

      final approvalEvents = <WorkflowApprovalRequestedEvent>[];
      final resolvedEvents = <WorkflowApprovalResolvedEvent>[];
      final requestSub = h.eventBus.on<WorkflowApprovalRequestedEvent>().listen(approvalEvents.add);
      final resolvedSub = h.eventBus.on<WorkflowApprovalResolvedEvent>().listen(resolvedEvents.add);

      await h.executor.execute(run, definition, context);
      await Future<void>.delayed(Duration.zero);
      await requestSub.cancel();
      await resolvedSub.cancel();

      final finalRun = await h.repository.getById('run-1');
      expect(finalRun?.status, equals(WorkflowRunStatus.completed));
      expect(finalRun?.totalTokens, equals(0));
      final allTasks = await h.taskService.list();
      expect(allTasks.where((t) => t.workflowRunId == 'run-1'), isEmpty);

      final data = finalRun?.contextJson['data'] as Map<String, dynamic>;
      expect(data['gate.status'], equals('accepted'));
      expect(data['gate.approval.status'], equals('approved'));
      final audit = data['_approval.auto_resolved.gate'] as Map<String, dynamic>;
      expect(audit['policy'], 'auto');
      expect(audit['source'], 'approval');
      expect(approvalEvents, hasLength(1));
      expect(resolvedEvents, hasLength(1));
      expect(resolvedEvents.single.stepId, 'gate');
    });

    test('approval step without timeoutSeconds waits indefinitely (no auto-cancel)', () async {
      final definition = h.makeDefinition(
        steps: [
          const WorkflowStep(id: 'gate', name: 'Gate', taskType: WorkflowTaskType.approval, prompts: ['Approve?']),
        ],
      );
      final run = h.makeRun(definition);
      await h.repository.insert(run);
      final context = WorkflowContext();

      await h.executor.execute(run, definition, context);

      final finalRun = await h.repository.getById('run-1');
      expect(finalRun?.status, equals(WorkflowRunStatus.awaitingApproval));
      expect(context['gate.approval.timeout_deadline'], isNull);
    });

    test('approval step with timeoutSeconds auto-cancels after timeout', () {
      final step = const WorkflowStep(
        id: 'gate',
        name: 'Gate',
        taskType: WorkflowTaskType.approval,
        prompts: ['Approve?'],
        timeoutSeconds: 1,
      );
      final definition = h.makeDefinition(steps: [step]);
      final run = h.makeRun(definition);
      final context = WorkflowContext();
      final timers = <String, Timer>{};
      final feedback = RecordingReviewFeedbackRepository();

      WorkflowRunStatus? cancelledStatus;
      String? cancelReason;
      WorkflowRun? pausedRun;

      fakeAsync((async) {
        final repository = InMemoryWorkflowRunRepository();
        unawaited(repository.insert(run));
        async.flushMicrotasks();

        unawaited(
          executeApprovalStep(
            run: run,
            step: step,
            context: context,
            stepIndex: 0,
            templateEngine: WorkflowTemplateEngine(),
            dependencies: ApprovalStepDependencies(
              eventBus: h.eventBus,
              repository: repository,
              persistContext: (_, _) async {},
              cancelRun: (updatedRun, _) async {
                final cancelled = updatedRun.copyWith(status: WorkflowRunStatus.cancelled);
                await repository.update(cancelled);
              },
              approvalTimers: timers,
              gateFeedback: WorkflowGateFeedback(feedback, h.executionRepositoryTransactor),
            ),
          ),
        );
        async.flushMicrotasks();

        unawaited(repository.getById('run-1').then((r) => pausedRun = r));
        async.flushMicrotasks();

        // Advance virtual time past the 1-second timeout.
        async.elapse(const Duration(seconds: 2));
        async.flushMicrotasks();

        unawaited(
          repository.getById('run-1').then((r) {
            cancelledStatus = r?.status;
            cancelReason = r?.contextJson['gate.approval.cancel_reason'] as String?;
          }),
        );
        async.flushMicrotasks();
      });

      expect(pausedRun?.status, equals(WorkflowRunStatus.awaitingApproval));
      expect(pausedRun?.contextJson['gate.approval.timeout_deadline'], isNotNull);
      expect(cancelledStatus, equals(WorkflowRunStatus.cancelled));
      expect(cancelReason, equals('timeout'));
      expect(feedback.appended, isEmpty, reason: 'a timeout writes no feedback row');
    });

    test('approval timeout runs workflow git cleanup', () async {
      final cleanupCalls = <({String runId, String projectId, String status, bool preserveWorktrees})>[];
      final cleanupCompleted = Completer<void>();
      final executor = h.makeExecutor(
        turnAdapter: standardTurnAdapter(
          cleanupWorkflowGit:
              ({required runId, required projectId, required status, required preserveWorktrees}) async {
                cleanupCalls.add((
                  runId: runId,
                  projectId: projectId,
                  status: status,
                  preserveWorktrees: preserveWorktrees,
                ));
                cleanupCompleted.complete();
              },
        ),
      );
      final definition = WorkflowDefinition(
        name: 'approval-cleanup',
        description: 'Approval timeout cleanup test',
        gitStrategy: const WorkflowGitStrategy(cleanup: true),
        steps: const [
          WorkflowStep(
            id: 'gate',
            name: 'Gate',
            taskType: WorkflowTaskType.approval,
            prompts: ['Approve?'],
            timeoutSeconds: 0,
          ),
        ],
      );
      final run = h.makeRun(definition).copyWith(variablesJson: const {'PROJECT': 'alpha'});
      final context = WorkflowContext(variables: const {'PROJECT': 'alpha'});

      await h.repository.insert(run);
      await executor.execute(run, definition, context);
      await cleanupCompleted.future;

      expect(cleanupCalls, hasLength(1));
      expect(cleanupCalls.single, (runId: 'run-1', projectId: 'alpha', status: 'cancelled', preserveWorktrees: false));
      final cancelledRun = await h.repository.getById(run.id);
      expect(cancelledRun?.status, WorkflowRunStatus.cancelled);
      expect(cancelledRun?.errorMessage, isNull);
    });

    test('approval step resolves prompt template from context', () async {
      final definition = h.makeDefinition(
        steps: [
          const WorkflowStep(
            id: 'gate',
            name: 'Gate',
            taskType: WorkflowTaskType.approval,
            prompts: ['Review result: {{context.prior_output}}'],
          ),
        ],
      );
      final run = h.makeRun(definition);
      await h.repository.insert(run);
      final context = WorkflowContext();
      context['prior_output'] = 'all tests pass';

      await h.executor.execute(run, definition, context);

      final finalRun = await h.repository.getById('run-1');
      expect(finalRun?.contextJson['gate.approval.message'], equals('Review result: all tests pass'));
    });

    group('a requested-event listener reading the run', () {
      Future<(WorkflowRun?, List<String>)> runApprovalGate({required String? approvals}) async {
        final definition = h.makeDefinition(
          steps: [
            const WorkflowStep(id: 'gate', name: 'Gate', taskType: WorkflowTaskType.approval, prompts: ['Approve?']),
          ],
        );
        final run = h.makeRun(definition).copyWith(contextJson: {'_workflow.approvals': ?approvals});
        await h.repository.insert(run);
        final context = WorkflowContext(data: {'_workflow.approvals': ?approvals});

        WorkflowRun? seenByListener;
        final order = <String>[];
        final requestedSub = h.eventBus.on<WorkflowApprovalRequestedEvent>().listen((e) {
          order.add('requested');
          unawaited(h.repository.getById(e.runId).then((r) => seenByListener = r));
        });
        final statusSub = h.eventBus
            .on<WorkflowRunStatusChangedEvent>()
            .where((e) => e.newStatus == WorkflowRunStatus.awaitingApproval)
            .listen((_) => order.add('status'));

        await h.executor.execute(run, definition, context);
        await Future<void>.delayed(Duration.zero);
        await requestedSub.cancel();
        await statusSub.cancel();
        return (seenByListener, order);
      }

      test('finds the pending approval of a manual gate, ahead of the status event', () async {
        final (seen, order) = await runApprovalGate(approvals: null);

        expect(seen?.status, WorkflowRunStatus.awaitingApproval);
        expect(seen?.contextJson['_approval.pending.stepId'], 'gate');
        expect(order, ['requested', 'status']);
      });

      test('finds no pending approval when the policy auto-resolves the gate', () async {
        final (seen, order) = await runApprovalGate(approvals: 'auto');

        expect(seen?.contextJson['_approval.pending.stepId'], isNull);
        expect(order, ['requested']);
      });
    });
  });

  group('gate feedback rows', () {
    WorkflowDefinition gateOnly() => h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'gate', name: 'Gate', taskType: WorkflowTaskType.approval, prompts: ['Approve?']),
      ],
    );

    test('auto approval hands one system row with empty text; auto-on-stall pauses with none', () async {
      final feedback = RecordingReviewFeedbackRepository();
      final executor = h.makeExecutor(gateFeedback: WorkflowGateFeedback(feedback, h.executionRepositoryTransactor));
      final definition = gateOnly();
      for (final (id, policy) in [('run-auto', 'auto'), ('run-stall', 'auto-on-stall')]) {
        final run = h.makeRun(definition).copyWith(id: id, contextJson: {'_workflow.approvals': policy});
        await h.repository.insert(run);
        await executor.execute(run, definition, WorkflowContext(data: {'_workflow.approvals': policy}));
      }

      expect((await h.repository.getById('run-auto'))?.status, WorkflowRunStatus.completed);
      expect((await h.repository.getById('run-stall'))?.status, WorkflowRunStatus.awaitingApproval);
      final row = feedback.appended.single;
      expect(
        (row.runId, row.stepId, row.taskId, row.resolution, row.text, row.resolver.kind, row.resolver.surface),
        ('run-auto', 'gate', null, ReviewFeedbackResolution.approved, '', ReviewResolverKind.system, 'system'),
      );
      expect(row.resolver.id, isNull);
    });

    test('an unexpected executor failure names the worktrees that keep uncommitted changes', () async {
      final service = WorkflowServiceTestHarness();
      await service.setUp();
      final workflows = service.feedbackService(
        turnAdapter: standardTurnAdapter(
          uncommittedWorktrees: ({required runId, required projectId}) async => ['/wt/$runId'],
        ),
      );
      addTearDown(() => service.tearDown(currentService: workflows));
      service.feedback.failAppends = true;

      final run = await workflows.start(
        gateOnly(),
        const {},
        origin: RunOrigin.unknown,
        approvals: WorkflowApprovalPolicy.auto,
      );
      await service.waitForRunStatus(run.id, WorkflowRunStatus.failed);

      expect(
        (await workflows.get(run.id))!.errorMessage,
        allOf(startsWith('Unexpected executor error'), endsWith('Uncommitted changes are kept in "/wt/${run.id}".')),
      );
    });

    test('an auto approval whose row cannot be written fails the run unapproved, and retry records it once', () async {
      final service = WorkflowServiceTestHarness();
      await service.setUp();
      final workflows = service.feedbackService();
      addTearDown(() => service.tearDown(currentService: workflows));
      service.feedback.failAppends = true;

      final run = await workflows.start(
        gateOnly(),
        const {},
        origin: RunOrigin.unknown,
        approvals: WorkflowApprovalPolicy.auto,
      );
      await service.waitForRunStatus(run.id, WorkflowRunStatus.failed);

      final failed = (await workflows.get(run.id))!;
      expect(failed.errorMessage, startsWith('Unexpected executor error'));
      expect(failed.currentStepIndex, 0);
      expect(failed.contextJson['gate.approval.status'], isNot('approved'));
      expect(service.feedback.appended, isEmpty);

      service.feedback.failAppends = false;
      await workflows.retry(run.id);
      await service.waitForRunStatus(run.id, WorkflowRunStatus.completed);

      expect(service.feedback.appended.map((row) => (row.runId, row.resolution, row.resolver.kind)), [
        (run.id, ReviewFeedbackResolution.approved, ReviewResolverKind.system),
      ]);
    });
  });
}
