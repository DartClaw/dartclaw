@Tags(['component'])
library;

import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        LoopIterationCompletedEvent,
        OutputConfig,
        TaskStatus,
        TaskStatusChangedEvent,
        WorkflowContext,
        WorkflowDefinition,
        WorkflowDefinitionParser,
        WorkflowDefinitionValidator,
        WorkflowExecutionCursor,
        WorkflowLoop,
        WorkflowStep,
        WorkflowStepCompletedEvent;
import 'package:test/test.dart';

import 'workflow_executor_test_support.dart' show WorkflowExecutorHarness;

const _inlineLoopExecutionYaml = '''
name: ordered-inline-loop
description: Inline loop authored in step order
steps:
  - id: gap-analysis
    name: Gap Analysis
    prompt: Analyze the implementation
  - id: remediation-loop
    name: Remediation Loop
    type: loop
    maxIterations: 3
    exitGate: re-review.status == accepted
    steps:
      - id: remediate
        name: Remediate
        prompt: Apply fixes
      - id: re-review
        name: Re-review
        prompt: Verify the fixes
  - id: update-state
    name: Update State
    prompt: Record the final result
''';

const _inlineEntryGateLoopYaml = '''
name: ordered-inline-entry-gate-loop
description: Inline loop with entry gate
steps:
  - id: gap-analysis
    name: Gap Analysis
    prompt: Analyze the implementation
  - id: remediation-loop
    name: Remediation Loop
    type: loop
    maxIterations: 3
    entryGate: gap-analysis.findings_count > 0
    exitGate: re-review.status == accepted
    steps:
      - id: remediate
        name: Remediate
        prompt: Apply fixes
      - id: re-review
        name: Re-review
        prompt: Verify the fixes
  - id: update-state
    name: Update State
    prompt: Record the final result
''';

void main() {
  final h = WorkflowExecutorHarness();
  setUp(h.setUp);
  tearDown(h.tearDown);

  test('exit gate passes on iteration 1: loop executes once', () async {
    final definition = WorkflowDefinition(
      name: 'test',
      description: 'Test',
      steps: [
        const WorkflowStep(id: 'loop-step1', name: 'LS1', prompts: ['Do ls1']),
      ],
      loops: [
        const WorkflowLoop(id: 'loop1', steps: ['loop-step1'], maxIterations: 5, exitGate: 'loop.loop1.iteration == 1'),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    var iterationCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      iterationCount++;
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    expect(iterationCount, equals(1));
    expect(context['loop.loop1.iteration'], equals(1));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });

  test('exit gate passes on iteration 2: loop executes twice', () async {
    final definition = WorkflowDefinition(
      name: 'test',
      description: 'Test',
      steps: [
        const WorkflowStep(id: 'ls1', name: 'LS1', prompts: ['Do ls1']),
      ],
      loops: [
        const WorkflowLoop(id: 'loop1', steps: ['ls1'], maxIterations: 5, exitGate: 'loop.loop1.iteration == 2'),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    expect(taskCount, equals(2));
    expect(context['loop.loop1.iteration'], equals(2));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });

  test('a failed exit gate keeps the run-level private context keys', () async {
    final definition = WorkflowDefinition(
      name: 'test',
      description: 'Test',
      steps: [
        const WorkflowStep(id: 'ls1', name: 'LS1', prompts: ['Do ls1']),
      ],
      loops: [
        const WorkflowLoop(id: 'loop1', steps: ['ls1'], maxIterations: 3, exitGate: 'loop.loop1.iteration == 2'),
      ],
    );
    final interaction = {'stepId': 'gate', 'nonce': 'a' * 32, 'issuedAt': '2026-11-18T10:00:00.000'};
    final context = WorkflowContext();
    final run = h
        .makeRun(definition)
        .copyWith(
          contextJson: {
            '_approval.interaction': interaction,
            '_workflow.git.approved_candidate': 'candidate-1',
            ...context.toJson(),
          },
        );
    await h.repository.insert(run);

    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    final finalRun = (await h.repository.getById('run-1'))!;
    expect(finalRun.status, WorkflowRunStatus.completed);
    expect(context['loop.loop1.iteration'], 2);
    expect(finalRun.contextJson['_approval.interaction'], interaction);
    expect(finalRun.contextJson['_workflow.git.approved_candidate'], 'candidate-1');
  });

  test('maxIterations circuit breaker: pauses when gate never passes', () async {
    final definition = WorkflowDefinition(
      name: 'test',
      description: 'Test',
      steps: [
        const WorkflowStep(id: 'ls1', name: 'LS1', prompts: ['Do ls1']),
      ],
      loops: [
        const WorkflowLoop(
          id: 'loop1',
          steps: ['ls1'],
          maxIterations: 2,
          exitGate: 'never.passes == true', // Will never be true.
        ),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    expect(taskCount, equals(2)); // 2 iterations executed.
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.failed));
    expect(finalRun?.errorMessage, contains('max iterations'));
    expect(finalRun?.errorMessage, contains('2'));
    expect(finalRun?.errorMessage, contains('loop1'));
  });

  test('loop step failure pauses workflow with iteration context', () async {
    final definition = WorkflowDefinition(
      name: 'test',
      description: 'Test',
      steps: [
        const WorkflowStep(id: 'ls1', name: 'LS1', prompts: ['Do ls1']),
      ],
      loops: [
        const WorkflowLoop(id: 'loop1', steps: ['ls1'], maxIterations: 3, exitGate: 'ls1.status == accepted'),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      await h.completeTask(e.taskId, status: TaskStatus.failed);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.failed));
    expect(finalRun?.errorMessage, contains('loop1'));
    expect(finalRun?.errorMessage, contains('LS1'));
  });

  test('loop.iteration counter set correctly each iteration', () async {
    final iterationsObserved = <int>[];
    final definition = WorkflowDefinition(
      name: 'test',
      description: 'Test',
      steps: [
        const WorkflowStep(id: 'ls1', name: 'LS1', prompts: ['Do ls1 iter {{context.loop.loop1.iteration}}']),
      ],
      loops: [
        const WorkflowLoop(id: 'loop1', steps: ['ls1'], maxIterations: 3, exitGate: 'loop.loop1.iteration == 3'),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      final iter = context['loop.loop1.iteration'] as int?;
      if (iter != null) iterationsObserved.add(iter);
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    expect(iterationsObserved, containsAll([1, 2, 3]));
    expect(context['loop.loop1.iteration'], equals(3));
  });

  test('context accumulated across iterations: latest output wins', () async {
    var callCount = 0;
    final definition = WorkflowDefinition(
      name: 'test',
      description: 'Test',
      steps: [
        const WorkflowStep(id: 'ls1', name: 'LS1', prompts: ['Do ls1'], outputs: {'analysis': OutputConfig()}),
      ],
      loops: [
        const WorkflowLoop(id: 'loop1', steps: ['ls1'], maxIterations: 3, exitGate: 'loop.loop1.iteration == 2'),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      callCount++;
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    expect(callCount, equals(2));
    // Context key 'ls1.status' should reflect last iteration.
    expect(context['ls1.status'], equals('accepted'));
  });

  test('loop cancellation: stops mid-iteration', () async {
    final definition = WorkflowDefinition(
      name: 'test',
      description: 'Test',
      steps: [
        const WorkflowStep(id: 'ls1', name: 'LS1', prompts: ['Do ls1']),
      ],
      loops: [
        const WorkflowLoop(id: 'loop1', steps: ['ls1'], maxIterations: 5, exitGate: 'loop.loop1.iteration == 5'),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    var taskCount = 0;
    var cancelled = false;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      cancelled = true; // Cancel after first loop task.
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context, isCancelled: () => cancelled);
    await sub.cancel();

    // Only 1 task executed before cancellation was detected.
    expect(taskCount, lessThanOrEqualTo(2));
  });

  test('multiple loops execute in declaration order', () async {
    final definition = WorkflowDefinition(
      name: 'test',
      description: 'Test',
      steps: [
        const WorkflowStep(id: 'ls1', name: 'LS1', prompts: ['Do ls1']),
        const WorkflowStep(id: 'ls2', name: 'LS2', prompts: ['Do ls2']),
      ],
      loops: [
        const WorkflowLoop(id: 'loop1', steps: ['ls1'], maxIterations: 3, exitGate: 'loop.loop1.iteration == 1'),
        const WorkflowLoop(id: 'loop2', steps: ['ls2'], maxIterations: 3, exitGate: 'loop.loop2.iteration == 1'),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    // Each loop runs 1 iteration = 2 tasks total.
    expect(taskCount, equals(2));
    expect(context['loop.loop1.iteration'], equals(1));
    expect(context['loop.loop2.iteration'], equals(1));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });

  test('sequential steps + loop: authored-order traversal executes the loop in place', () async {
    final definition = WorkflowDefinition(
      name: 'test',
      description: 'Test',
      steps: [
        const WorkflowStep(id: 'seq1', name: 'Seq1', prompts: ['Do seq1']),
        const WorkflowStep(id: 'seq2', name: 'Seq2', prompts: ['Do seq2']),
        const WorkflowStep(id: 'ls1', name: 'LS1', prompts: ['Do ls1']),
      ],
      loops: [
        const WorkflowLoop(id: 'loop1', steps: ['ls1'], maxIterations: 2, exitGate: 'loop.loop1.iteration == 1'),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    // 2 sequential steps + 1 loop step.
    expect(taskCount, equals(3));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });

  test('LoopIterationCompletedEvent fired after each iteration', () async {
    final definition = WorkflowDefinition(
      name: 'test',
      description: 'Test',
      steps: [
        const WorkflowStep(id: 'ls1', name: 'LS1', prompts: ['Do ls1']),
      ],
      loops: [
        const WorkflowLoop(id: 'loop1', steps: ['ls1'], maxIterations: 3, exitGate: 'loop.loop1.iteration == 2'),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    final loopEvents = <LoopIterationCompletedEvent>[];
    final loopSub = h.eventBus.on<LoopIterationCompletedEvent>().listen(loopEvents.add);

    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();
    await loopSub.cancel();

    expect(loopEvents.length, equals(2));
    expect(loopEvents[0].iteration, equals(1));
    expect(loopEvents[0].gateResult, isFalse);
    expect(loopEvents[1].iteration, equals(2));
    expect(loopEvents[1].gateResult, isTrue);
    expect(loopEvents[0].loopId, equals('loop1'));
    expect(loopEvents[0].maxIterations, equals(3));
  });

  test('loop crash recovery: resumes from specified loop + iteration', () async {
    final definition = WorkflowDefinition(
      name: 'test',
      description: 'Test',
      steps: [
        const WorkflowStep(id: 'ls1', name: 'LS1', prompts: ['Do ls1']),
      ],
      loops: [
        const WorkflowLoop(id: 'loop1', steps: ['ls1'], maxIterations: 3, exitGate: 'loop.loop1.iteration == 2'),
      ],
    );

    final run = h.makeRun(definition);
    // Seed loop tracking state — as if crashed mid iteration 2.
    final seededRun = run.copyWith(contextJson: {'_loop.current.id': 'loop1', '_loop.current.iteration': 2});
    await h.repository.insert(seededRun);
    final context = WorkflowContext();

    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      await h.completeTask(e.taskId);
    });

    // Resume from iteration 2 using the persisted loop cursor.
    await h.executor.execute(
      seededRun,
      definition,
      context,
      startFromStepIndex: definition.steps.length,
      startCursor: WorkflowExecutionCursor.loop(loopId: 'loop1', stepIndex: 0, iteration: 2),
    );
    await sub.cancel();

    // Only 1 task: iteration 2 (gate passes on iteration 2).
    expect(taskCount, equals(1));
    expect(context['loop.loop1.iteration'], equals(2));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });

  test('step with parallel:true inside loop executes sequentially (no crash)', () async {
    final definition = WorkflowDefinition(
      name: 'test',
      description: 'Test',
      steps: [
        // parallel:true inside loop should be ignored (warning logged).
        const WorkflowStep(id: 'ls1', name: 'LS1', prompts: ['Do ls1'], parallel: true),
      ],
      loops: [
        const WorkflowLoop(id: 'loop1', steps: ['ls1'], maxIterations: 2, exitGate: 'loop.loop1.iteration == 1'),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    // Executes 1 task sequentially (parallel flag ignored in loop).
    expect(taskCount, equals(1));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });

  test('loop budget exceeded: pauses with budget message', () async {
    final definition = WorkflowDefinition(
      name: 'test',
      description: 'Test',
      maxTokens: 100,
      steps: [
        const WorkflowStep(id: 'ls1', name: 'LS1', prompts: ['Do ls1']),
      ],
      loops: [
        const WorkflowLoop(id: 'loop1', steps: ['ls1'], maxIterations: 3, exitGate: 'loop.loop1.iteration == 3'),
      ],
    );

    var run = h.makeRun(definition);
    run = run.copyWith(totalTokens: 100); // Already at budget.
    await h.repository.insert(run);
    final context = WorkflowContext();

    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      taskCount++;
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    expect(taskCount, equals(0));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.failed));
    expect(finalRun?.errorMessage, contains('budget'));
  });

  test('a loop that converges on its exit gate advances the run', () async {
    final definition = WorkflowDefinition(
      name: 'test',
      description: 'Test',
      steps: const [
        WorkflowStep(id: 'ls1', name: 'LS1', prompts: ['Do ls1']),
      ],
      loops: const [
        WorkflowLoop(id: 'loop1', steps: ['ls1'], maxIterations: 2, exitGate: 'loop.loop1.iteration == 1'),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    expect(taskCount, equals(1));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });

  test('inline loop executes in authored order before following sibling steps', () async {
    final definition = WorkflowDefinitionParser().parse(_inlineLoopExecutionYaml);
    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    final completedStepIds = <String>[];
    final taskSub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      await h.completeTask(e.taskId);
    });
    final stepSub = h.eventBus.on<WorkflowStepCompletedEvent>().listen((event) {
      completedStepIds.add(event.stepId);
    });

    await h.executor.execute(run, definition, context);
    await taskSub.cancel();
    await stepSub.cancel();

    expect(completedStepIds, equals(['gap-analysis', 'remediate', 're-review', 'update-state']));

    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });

  test('inline loop entry gate skips the loop body when findings_count is zero', () async {
    final definition = WorkflowDefinitionParser().parse(_inlineEntryGateLoopYaml);
    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext(data: {'gap-analysis.findings_count': 0});

    final completedStepIds = <String>[];
    final taskSub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      await h.completeTask(e.taskId);
    });
    final stepSub = h.eventBus.on<WorkflowStepCompletedEvent>().listen((event) {
      completedStepIds.add(event.stepId);
    });

    await h.executor.execute(run, definition, context);
    await taskSub.cancel();
    await stepSub.cancel();

    expect(completedStepIds, equals(['gap-analysis', 'update-state']));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });

  test('inline loop entry gate executes the loop body when findings_count is positive', () async {
    final definition = WorkflowDefinitionParser().parse(_inlineEntryGateLoopYaml);
    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext(data: {'gap-analysis.findings_count': 3});

    final completedStepIds = <String>[];
    final taskSub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      await h.completeTask(e.taskId);
    });
    final stepSub = h.eventBus.on<WorkflowStepCompletedEvent>().listen((event) {
      completedStepIds.add(event.stepId);
    });

    await h.executor.execute(run, definition, context);
    await taskSub.cancel();
    await stepSub.cancel();

    expect(completedStepIds, equals(['gap-analysis', 'remediate', 're-review', 'update-state']));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });

  test('legacy loops execute in authored-order model at first loop step without side-table ordering drift', () async {
    final definition = WorkflowDefinition(
      name: 'legacy-side-table',
      description: 'Legacy loops side table compatibility',
      steps: [
        const WorkflowStep(id: 'setup', name: 'Setup', prompts: ['Setup']),
        const WorkflowStep(id: 'remediate', name: 'Remediate', prompts: ['Fix']),
        const WorkflowStep(id: 'middle', name: 'Middle', prompts: ['Middle']),
        const WorkflowStep(id: 're-review', name: 'Re-review', prompts: ['Review']),
        const WorkflowStep(id: 'after', name: 'After', prompts: ['After']),
      ],
      loops: [
        const WorkflowLoop(
          id: 'legacy-loop',
          steps: ['remediate', 're-review'],
          maxIterations: 2,
          exitGate: 're-review.status == accepted',
        ),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    final completedStepIds = <String>[];
    final taskSub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      await h.completeTask(e.taskId);
    });
    final stepSub = h.eventBus.on<WorkflowStepCompletedEvent>().listen((event) {
      completedStepIds.add(event.stepId);
    });

    await h.executor.execute(run, definition, context);
    await taskSub.cancel();
    await stepSub.cancel();

    expect(completedStepIds, equals(['setup', 'remediate', 're-review', 'middle', 'after']));
  });

  test('executor dispatches loop-owned body steps in authored order (smoke test)', () async {
    final definition = WorkflowDefinition(
      name: 'test-workflow',
      description: 'Test',
      steps: [
        const WorkflowStep(id: 'step1', name: 'Step 1', prompts: ['Do step 1']),
        const WorkflowStep(id: 'step2', name: 'Step 2 (loop-owned)', prompts: ['Loop body']),
        const WorkflowStep(id: 'step3', name: 'Step 3', prompts: ['Do step 3']),
      ],
      loops: [
        const WorkflowLoop(id: 'loop1', steps: ['step2'], maxIterations: 3, exitGate: 'step2.status == accepted'),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    final executedTaskIds = <String>[];
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      final task = await h.taskService.get(e.taskId);
      if (task != null) executedTaskIds.add(e.taskId);
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    // Authored order: step1 → loop(step2) → step3. Exit gate passes immediately.
    expect(executedTaskIds.length, equals(3));

    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });

  test('a fix step reads the failing check and the latest re-check output each iteration', () async {
    final counter = File('${h.tempDir.path}/rechecks')..writeAsStringSync('0');
    final definition = WorkflowDefinitionParser().parse(
      r'''
name: verify-remediate
description: check, then fix until the re-check passes
steps:
  - id: check
    name: Check
    type: bash
    script: printf 'check failed'; exit 2
    onError: continue
  - id: check-fix
    name: Check Fix
    type: loop
    maxIterations: 3
    entryGate: "check.exitCode != 0"
    exitGate: "recheck.exitCode == 0"
    steps:
      - id: fix
        name: Fix
        prompt: Fix the failing check.
        inputs: [check.stdout, recheck.stdout, recheck.exitCode]
      - id: recheck
        name: Recheck
        type: bash
        script: >-
          n=$(($(cat COUNTER) + 1)); echo $n > COUNTER;
          printf 'recheck %s failed' $n; [ $n -ge 2 ] || exit 3
        onError: continue
'''
          .replaceAll('COUNTER', counter.path),
    );
    expect(WorkflowDefinitionValidator().validate(definition).errors, isEmpty);
    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    final fixPrompts = <String>[];
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      fixPrompts.add((await h.taskService.get(e.taskId))!.description);
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    expect((await h.repository.getById(run.id))?.status, WorkflowRunStatus.completed);
    expect(fixPrompts, hasLength(2));
    expect(fixPrompts[0], contains('<check_stdout>\ncheck failed\n</check_stdout>'));
    expect(fixPrompts[0], contains('<recheck_stdout>\n_(empty)_\n</recheck_stdout>'));
    expect(fixPrompts[1], contains('<recheck_stdout>\nrecheck 1 failed\n</recheck_stdout>'));
    expect(fixPrompts[1], contains('<recheck_exitCode>\n3\n</recheck_exitCode>'));
    expect(context['recheck.exitCode'], 0);
  });

  test('in a foreach body, a loop that re-runs the check gives the fix step the latest check output', () async {
    final counter = File('${h.tempDir.path}/checks')..writeAsStringSync('0');
    final definition = WorkflowDefinitionParser().parse(
      r'''
name: per-item-verify-remediate
description: per item, check and fix until the check passes
steps:
  - id: items
    name: Items
    type: foreach
    map_over: items
    onFailure: fail
    steps:
      - id: check-fix
        name: Check Fix
        type: loop
        maxIterations: 3
        exitGate: "check.exitCode == 0"
        steps:
          - id: check
            name: Check
            type: bash
            script: >-
              n=$(($(cat COUNTER) + 1)); echo $n > COUNTER;
              printf 'check %s failed' $n; [ $((n % 3)) -eq 0 ] || exit 4
            onError: continue
          - id: fix
            name: Fix
            entryGate: "check.exitCode != 0"
            prompt: Fix the failing check.
            inputs: [check.stdout, check.exitCode]
'''
          .replaceAll('COUNTER', counter.path),
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext()..['items'] = ['A', 'B'];

    final fixPrompts = <String>[];
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      fixPrompts.add((await h.taskService.get(e.taskId))!.description);
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    expect((await h.repository.getById(run.id))?.status, WorkflowRunStatus.completed);
    // Item A fails checks 1 and 2 and passes 3; item B fails 4 and 5 and passes 6.
    expect(
      [for (final prompt in fixPrompts) RegExp(r'<check_stdout>\n(.*)\n</check_stdout>').firstMatch(prompt)![1]],
      ['check 1 failed', 'check 2 failed', 'check 4 failed', 'check 5 failed'],
    );
    expect(fixPrompts, everyElement(contains('<check_exitCode>\n4\n</check_exitCode>')));
  });
}
