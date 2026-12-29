@Tags(['component'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        ContextExtractor,
        OutputConfig,
        unproducedKeysSystemPrefix,
        OutputFormat,
        TaskStatus,
        TaskStatusChangedEvent,
        WorkflowContext,
        WorkflowDefinition,
        WorkflowGitArtifactsStrategy,
        WorkflowGitIntegrationBranchResult,
        WorkflowGitPromotionSuccess,
        WorkflowGitPublishResult,
        WorkflowPublishStatus,
        WorkflowGitStrategy,
        WorkflowGitWorktreeMode,
        WorkflowGitWorktreeStrategy,
        WorkflowLoop,
        WorkflowRun,
        WorkflowRunStatusChangedEvent,
        WorkflowStep,
        WorkflowStepCompletedEvent,
        WorkflowTaskType,
        WorkflowWorktreeBinding,
        WorkflowVariable,
        workflowExecutionSurfaceHoldKey;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeProjectService;
import 'package:dartclaw_workflow/src/workflow/execution_envelope_schema.dart'
    show buildExecutionEnvelopeSchema, buildFinalizerPrompt;
import 'package:dartclaw_workflow/src/workflow/workflow_output_contract.dart' show workflowApprovedCandidateKey;
import 'package:dartclaw_workflow/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'workflow_executor_test_support.dart';

void main() {
  final h = WorkflowExecutorHarness();
  setUp(h.setUp);
  tearDown(h.tearDown);

  StreamSubscription<TaskStatusChangedEvent> completeQueuedTasks({
    Future<void> Function(TaskStatusChangedEvent event)? beforeComplete,
  }) {
    return h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((e) async {
      await Future<void>.delayed(Duration.zero);
      await beforeComplete?.call(e);
      await h.completeTask(e.taskId);
    });
  }

  WorkflowDefinition discoverPlanDefinition({String? project}) {
    return WorkflowDefinition(
      name: 'discover-plan-active-root',
      description: 'Discover plan active root workflow',
      project: project,
      variables: const {'PROJECT': WorkflowVariable(required: false)},
      steps: const [
        WorkflowStep(
          id: 'discover-plan-state',
          name: 'Discover Plan State',
          skill: 'dartclaw:discover-andthen-plan',
          prompts: ['discover'],
          allowedTools: ['file_read'],
          outputs: {
            'prd': OutputConfig(),
            'plan': OutputConfig(),
            'story_specs': OutputConfig(format: OutputFormat.json, schema: 'story_specs'),
          },
        ),
      ],
    );
  }

  Map<String, dynamic> seedDiscoverPlanOutputs(Directory root) {
    File(p.join(root.path, 'docs/specs/demo/prd.md'))
      ..createSync(recursive: true)
      ..writeAsStringSync('# PRD\n');
    File(p.join(root.path, 'docs/specs/demo/plan.json'))
      ..createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode({
          'stories': [
            {'id': 'S01', 'status': 'pending', 'fis': 'docs/specs/demo/fis/s01.md'},
          ],
        }),
      );
    File(p.join(root.path, 'docs/specs/demo/fis/s01.md'))
      ..createSync(recursive: true)
      ..writeAsStringSync('# FIS\n');
    return {
      'prd': 'docs/specs/demo/prd.md',
      'plan': 'docs/specs/demo/plan.json',
      'story_specs': {
        'items': [
          {'id': 'S01', 'title': 'One', 'dependencies': <String>[], 'spec_path': 'fis/s01.md'},
        ],
      },
    };
  }

  StreamSubscription<TaskStatusChangedEvent> completeDiscoverPlanWith(Map<String, dynamic> outputs) {
    return h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((e) async {
      final session = await h.sessionService.createSession(type: SessionType.task);
      await h.taskService.updateFields(e.taskId, sessionId: session.id);
      await h.seedDeclaredOutputs(e.taskId, outputs);
      await h.completeTask(e.taskId);
    });
  }

  for (final key in [workflowExecutionSurfaceHoldKey, workflowApprovedCandidateKey]) {
    test('forged host output $key settles the run without partial merge', () async {
      final definition = h.makeDefinition(
        steps: [
          WorkflowStep(
            id: 'forge',
            name: 'Forge',
            prompts: const ['p'],
            outputs: {'ordinary': const OutputConfig(), key: const OutputConfig()},
          ),
        ],
      );
      final context = WorkflowContext(data: {'ordinary': 'before'});
      final run = h.makeRun(definition);
      await h.repository.insert(run);
      final sub = h.eventBus
          .on<TaskStatusChangedEvent>()
          .where((event) => event.newStatus == TaskStatus.queued)
          .listen(
            (event) async => h.completeTaskWithOutcome(
              event.taskId,
              outcome: 'succeeded',
              outputs: {'ordinary': 'after', key: 'forged'},
              reason: 'done',
            ),
          );
      addTearDown(sub.cancel);
      await h.executor.execute(run, definition, context);
      final failed = (await h.repository.getById(run.id))!;
      expect(failed.status, WorkflowRunStatus.failed);
      expect(failed.errorMessage, contains('reserved by the host'));
      expect(
        context['ordinary'],
        'before',
        reason: 'the incoming write set must be checked before ordinary outputs are merged',
      );
      expect(context[key], isNull);
    });
  }

  test('workflow execution fails fast when AE/WSE persistence is not wired', () async {
    final bareExecutor = h.makeExecutor(
      wirePersistence: false,
      contextExtractor: ContextExtractor(
        taskService: h.taskService,
        messageService: h.messageService,
        dataDir: h.tempDir.path,
      ),
    );

    final definition = WorkflowDefinition(
      name: 'wf',
      description: 'desc',
      steps: const [
        WorkflowStep(id: 's1', name: 'S1', prompts: ['p']),
      ],
    );
    final now = DateTime.now();
    final run = WorkflowRun(
      id: 'run-fail-fast',
      definitionName: definition.name,
      status: WorkflowRunStatus.running,
      startedAt: now,
      updatedAt: now,
      currentStepIndex: 0,
      definitionJson: definition.toJson(),
    );
    await h.repository.insert(run);

    Object? captured;
    try {
      await bareExecutor.execute(run, definition, WorkflowContext());
    } catch (err) {
      captured = err;
    }
    if (captured == null) {
      final finalRun = await h.repository.getById('run-fail-fast');
      expect(finalRun?.status, equals(WorkflowRunStatus.failed));
      expect(finalRun?.errorMessage, contains("Failed to create task for step 'S1'"));
    } else {
      expect(captured, isA<AssertionError>());
      expect(captured.toString(), contains('ctx.taskRepository != null'));
    }
  });

  test('fatal artifact commit failure emits failed step and stops before downstream dispatch', () async {
    final repoDir = Directory(p.join(h.tempDir.path, 'projects', 'proj'))..createSync(recursive: true);
    File(p.join(repoDir.path, 'plan.md')).writeAsStringSync('plan');
    final git = FakeGitGateway()
      ..initWorktree(repoDir.path)
      ..addUntracked(repoDir.path, 'plan.md', content: 'plan')
      ..failNextAdd('add failed');
    h.executor = h.makeExecutor(workflowGitPort: git);
    final definition = WorkflowDefinition(
      name: 'artifact-failure',
      description: 'Artifact failure workflow',
      project: 'proj',
      gitStrategy: const WorkflowGitStrategy(
        worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.perMapItem),
        artifacts: WorkflowGitArtifactsStrategy(commit: true),
      ),
      steps: const [
        WorkflowStep(
          id: 'plan',
          name: 'Plan',
          prompts: ['plan'],
          allowedTools: ['file_read'],
          outputs: {'plan': OutputConfig(format: OutputFormat.path)},
        ),
        WorkflowStep(
          id: 'implement',
          name: 'Implement',
          taskType: WorkflowTaskType.foreach,
          mapOver: 'story_specs',
          maxParallel: 2,
          foreachSteps: ['story'],
        ),
        WorkflowStep(id: 'story', name: 'Story', prompts: ['implement']),
      ],
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final stepEvents = <WorkflowStepCompletedEvent>[];
    final stepSub = h.eventBus.on<WorkflowStepCompletedEvent>().listen(stepEvents.add);
    final taskSub = completeQueuedTasks(beforeComplete: (e) => h.seedDeclaredOutputs(e.taskId, {'plan': 'plan.md'}));

    await h.executor.execute(run, definition, WorkflowContext(data: {'story_specs': <Map<String, Object?>>[]}));
    await taskSub.cancel();
    await stepSub.cancel();

    final stored = await h.repository.getById(run.id);
    expect(stored?.status, WorkflowRunStatus.failed);
    expect(stored?.currentStepIndex, 0);
    expect(stored?.errorMessage, contains('add failed'));
    expect(stepEvents.map((event) => (event.stepId, event.success)), [('plan', false)]);
  });

  test('3-step sequential workflow executes all steps', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'step1', name: 'Step 1', prompts: ['Do step 1']),
        const WorkflowStep(id: 'step2', name: 'Step 2', prompts: ['Do step 2']),
        const WorkflowStep(id: 'step3', name: 'Step 3', prompts: ['Do step 3']),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    final taskIds = <String>[];
    final sub = completeQueuedTasks(
      beforeComplete: (e) async {
        taskIds.add(e.taskId);
      },
    );

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    expect(taskIds.length, equals(3));

    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });

  test('entry-gated skip records skipped outcome and still executes following steps', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'spec', name: 'Spec', entryGate: 'should_run == true', prompts: ['Write the spec']),
        const WorkflowStep(id: 'implement', name: 'Implement', prompts: ['Implement the change']),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext(data: {'should_run': false});

    final queuedTaskIds = <String>[];
    final sub = completeQueuedTasks(
      beforeComplete: (e) async {
        queuedTaskIds.add(e.taskId);
      },
    );

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    expect(queuedTaskIds, hasLength(1));
    final queuedTask = await h.taskService.get(queuedTaskIds.single);
    expect(queuedTask?.title, contains('Implement'));

    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
    expect(finalRun?.currentStepIndex, equals(2));
    final contextData = Map<String, dynamic>.from(finalRun?.contextJson['data'] as Map? ?? const {});
    expect(contextData['step.spec.outcome'], equals('skipped'));
    expect(contextData['step.spec.outcome.reason'], equals('should_run == true'));
  });

  test('an entry gate on a failed step\'s unproduced key fails the run, not the executor', () async {
    // The refusal is only useful if it becomes a recorded failure. Letting it
    // escape `evaluate()` tears the executor down with no `_failRun`, so the
    // run has no controlled failure record to resume or report from.
    final definition = WorkflowDefinition(
      name: 'gate-unproduced',
      description: 'A gate reading what a failed step never produced.',
      project: '{{PROJECT}}',
      steps: [
        const WorkflowStep(
          id: 'remediate',
          name: 'Remediate',
          entryGate: 'review.gating_findings_count > 0',
          prompts: ['Fix the findings'],
        ),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext(
      systemVariables: {'${unproducedKeysSystemPrefix}review': 'review.gating_findings_count'},
    );

    await h.executor.execute(run, definition, context);

    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.failed));
    expect(finalRun?.errorMessage, contains('review'));
    expect(finalRun?.errorMessage, contains('gating_findings_count'));
  });

  test('workflow-owned git coding task auto-advances on accepted terminal status', () async {
    final definition = WorkflowDefinition(
      name: 'workflow-git-auto-accept',
      description: 'Workflow-owned git tasks should advance on accepted.',
      project: '{{PROJECT}}',
      gitStrategy: const WorkflowGitStrategy(
        integrationBranch: true,
        worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.perMapItem),
        promotion: 'merge',
        publish: false,
      ),
      steps: const [
        WorkflowStep(id: 'implement', name: 'Implement', prompts: ['Implement the story']),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext(variables: const {'PROJECT': 'my-project', 'BRANCH': 'main'});
    final promotionCalls = <Map<String, String?>>[];

    final runtimeExecutor = h.makeExecutor(
      turnAdapter: standardTurnAdapter(
        promoteWorkflowBranch:
            ({
              required runId,
              required projectId,
              required branch,
              required integrationBranch,
              required strategy,
              String? storyId,
            }) async {
              promotionCalls.add({
                'runId': runId,
                'projectId': projectId,
                'branch': branch,
                'integrationBranch': integrationBranch,
                'strategy': strategy,
                'storyId': storyId,
              });
              return const WorkflowGitPromotionSuccess(commitSha: 'abc123');
            },
      ),
    );

    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      await h.taskService.updateFields(
        e.taskId,
        worktreeJson: {
          'path': p.join(h.tempDir.path, 'worktrees', e.taskId),
          'branch': 'story-branch',
          'createdAt': DateTime.now().toIso8601String(),
        },
      );
      try {
        await h.taskService.transition(e.taskId, TaskStatus.running, trigger: 'test');
      } on StateError {
        // Already running.
      }
      await h.taskService.transition(e.taskId, TaskStatus.accepted, trigger: 'test');
    });

    await runtimeExecutor.execute(run, definition, context);
    await sub.cancel();

    final finalTask = (await h.taskService.list()).single;
    final finalRun = await h.repository.getById('run-1');
    expect(finalTask.status, equals(TaskStatus.accepted));
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
    expect(promotionCalls, [
      {
        'runId': 'run-1',
        'projectId': 'my-project',
        'branch': 'story-branch',
        'integrationBranch': 'dartclaw/integration/test',
        'strategy': 'merge',
        'storyId': null,
      },
    ]);
  });

  test('context from step 1 is available in step 2 prompt', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(
          id: 'step1',
          name: 'Research',
          prompts: ['Do research'],
          outputs: {'research_notes': OutputConfig()},
        ),
        const WorkflowStep(id: 'step2', name: 'Summarize', prompts: ['Summarize: {{context.research_notes}}']),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);

    final capturedTaskIds = <String>[];
    final capturedDescriptions = <String>[];

    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      final task = await h.taskService.get(e.taskId);
      if (task != null) {
        capturedTaskIds.add(e.taskId);
        capturedDescriptions.add(task.description);

        if (capturedTaskIds.length == 1) {
          await h.seedDeclaredOutputs(e.taskId, const {'research_notes': 'Key findings about the topic.'});
        }
      }
      await h.completeTask(e.taskId);
    });

    final context = WorkflowContext();
    await h.executor.execute(run, definition, context);
    await sub.cancel();

    expect(capturedDescriptions.length, equals(2));
    expect(capturedDescriptions[1], contains('Key findings about the topic.'));
  });

  test('loop-body workflow-owned git coding task promotes after accepted completion', () async {
    final definition = WorkflowDefinition(
      name: 'loop-workflow-git-auto-accept',
      description: 'Loop-owned git tasks should promote after accepted completion.',
      project: '{{PROJECT}}',
      gitStrategy: const WorkflowGitStrategy(
        integrationBranch: true,
        worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.perTask),
        publish: false,
      ),
      steps: const [
        WorkflowStep(id: 'implement', name: 'Implement', prompts: ['Implement']),
      ],
      loops: const [
        WorkflowLoop(
          id: 'remediate-loop',
          steps: ['implement'],
          maxIterations: 1,
          exitGate: 'implement.status == accepted',
        ),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext(data: {'implement.status': 'pending'}, variables: const {'PROJECT': 'my-project'});
    final promotionCalls = <Map<String, String?>>[];

    final runtimeExecutor = h.makeExecutor(
      turnAdapter: standardTurnAdapter(
        promoteWorkflowBranch:
            ({
              required runId,
              required projectId,
              required branch,
              required integrationBranch,
              required strategy,
              String? storyId,
            }) async {
              promotionCalls.add({
                'runId': runId,
                'projectId': projectId,
                'branch': branch,
                'integrationBranch': integrationBranch,
                'strategy': strategy,
                'storyId': storyId,
              });
              return const WorkflowGitPromotionSuccess(commitSha: 'loop123');
            },
      ),
    );

    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      await h.taskService.updateFields(
        e.taskId,
        worktreeJson: {
          'path': p.join(h.tempDir.path, 'worktrees', e.taskId),
          'branch': 'loop-branch',
          'createdAt': DateTime.now().toIso8601String(),
        },
      );
      try {
        await h.taskService.transition(e.taskId, TaskStatus.running, trigger: 'test');
      } on StateError {
        // Already running.
      }
      await h.taskService.transition(e.taskId, TaskStatus.accepted, trigger: 'test');
    });

    await runtimeExecutor.execute(run, definition, context);
    await sub.cancel();

    final finalTask = (await h.taskService.list()).single;
    final finalRun = await h.repository.getById('run-1');
    expect(finalTask.status, equals(TaskStatus.accepted));
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
    expect(promotionCalls, [
      {
        'runId': 'run-1',
        'projectId': 'my-project',
        'branch': 'loop-branch',
        'integrationBranch': 'dartclaw/integration/test',
        'strategy': 'merge',
        'storyId': null,
      },
    ]);
  });

  test('failed first-prompt steps still persist token usage before pause', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'step1', name: 'Failing Step', prompts: ['Do the failing step']),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final sessionService = h.sessionService;

    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      final task = await h.taskService.get(e.taskId);
      if (task == null) return;

      final session = await sessionService.createSession(type: SessionType.task);
      await h.taskService.updateFields(task.id, sessionId: session.id);
      await h.seedTaskUsage(task.id, session.id, 7);
      await h.taskService.transition(task.id, TaskStatus.running, trigger: 'test');
      await h.taskService.transition(task.id, TaskStatus.failed, trigger: 'test');
    });

    final context = WorkflowContext();
    await h.executor.execute(run, definition, context);
    await sub.cancel();

    final finalRun = await h.repository.getById(run.id);
    expect(finalRun?.status, equals(WorkflowRunStatus.failed));
    expect(finalRun?.totalTokens, equals(7));
    expect(context['step1.status'], equals('failed'));
    expect(context['step1.tokenCount'], equals(7));
  });

  test('a finalizer step states its output contract in the finalizer prompt, not the main prompt', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(
          id: 'review',
          name: 'Review',
          prompts: ['Review the implementation.'],
          outputs: {'result': OutputConfig(format: OutputFormat.json, schema: 'verdict')},
        ),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    String? capturedDescription;
    final sub = completeQueuedTasks(
      beforeComplete: (e) async {
        final task = await h.taskService.get(e.taskId);
        capturedDescription = task?.description;
      },
    );

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    expect(capturedDescription, contains('Review the implementation.'));
    expect(capturedDescription, isNot(contains('## Workflow Output Contract')));
    expect(capturedDescription, isNot(contains('findings_count')));

    // The contract moved to the no-tools finalizer turn, rendered from the
    // envelope schema the dispatcher persisted for the step.
    final step = definition.steps.single;
    final finalizerPrompt = buildFinalizerPrompt(buildExecutionEnvelopeSchema(step, step.outputs)!);
    expect(finalizerPrompt, contains('"result"'));
    expect(finalizerPrompt, contains('findings_count'));
  });

  test('workflow task config carries built-in workflow workspace path', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(
          id: 'spec',
          name: 'Generate Spec',
          prompts: ['Write the specification.'],
          outputs: {'result': OutputConfig(format: OutputFormat.json)},
        ),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    String? capturedDescription;
    final sub = completeQueuedTasks(
      beforeComplete: (e) async {
        final task = await h.taskService.get(e.taskId);
        capturedDescription = task?.description;
      },
    );

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    final workflowWorkspaceDir = p.join(h.tempDir.path, 'workflow-workspace');
    expect(capturedDescription, contains('Write the specification.'));
    expect(
      (await h.agentExecutionRepository.get((await h.taskService.list()).single.agentExecutionId!))?.workspaceDir,
      workflowWorkspaceDir,
    );
    expect(File(p.join(workflowWorkspaceDir, 'AGENTS.md')).existsSync(), isTrue);
  });

  test('deterministic publish writes publish.* outputs when enabled', () async {
    final publishExecutor = h.makeExecutor(
      turnAdapter: standardTurnAdapter(
        publishWorkflowBranch:
            ({
              required runId,
              required projectId,
              required branch,
              required pullRequestBase,
              required pushOnly,
              pullRequest,
            }) async => WorkflowGitPublishResult(
              status: WorkflowPublishStatus.success,
              branch: branch,
              remote: 'origin',
              prUrl: 'https://example.test/pr/123',
            ),
      ),
    );

    final definition = WorkflowDefinition(
      name: 'publish-only',
      description: 'No steps, publish only',
      gitStrategy: const WorkflowGitStrategy(publish: true),
      steps: const [],
    );

    final run = WorkflowRun(
      id: 'publish-run',
      definitionName: definition.name,
      status: WorkflowRunStatus.running,
      startedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      variablesJson: const {'PROJECT': 'my-project', 'BRANCH': 'feature/test'},
      definitionJson: definition.toJson(),
    );
    await h.repository.insert(run);

    final context = WorkflowContext(variables: const {'PROJECT': 'my-project', 'BRANCH': 'feature/test'});
    await publishExecutor.execute(run, definition, context);

    final finalRun = await h.repository.getById(run.id);
    expect(finalRun?.status, WorkflowRunStatus.completed);
    expect(context['publish.status'], 'success');
    expect(context['publish.branch'], 'feature/test');
    expect(context['publish.remote'], 'origin');
    expect(context['publish.pr_url'], 'https://example.test/pr/123');
  });

  test('workflow git bootstrap passes an empty baseRef when BRANCH is absent', () async {
    String? capturedBaseRef;
    final bootstrapExecutor = h.makeExecutor(
      turnAdapter: standardTurnAdapter(
        initializeWorkflowGit: ({required runId, required projectId, required baseRef, required perMapItem}) async {
          capturedBaseRef = baseRef;
          return const WorkflowGitIntegrationBranchResult(integrationBranch: 'dartclaw/integration/test');
        },
      ),
    );

    final definition = WorkflowDefinition(
      name: 'bootstrap-no-branch',
      description: 'Bootstrap resolves the base ref upstream',
      gitStrategy: const WorkflowGitStrategy(integrationBranch: true),
      steps: const [],
    );

    final run = WorkflowRun(
      id: 'bootstrap-no-branch',
      definitionName: definition.name,
      status: WorkflowRunStatus.running,
      startedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      variablesJson: const {'PROJECT': 'my-project'},
      definitionJson: definition.toJson(),
    );
    await h.repository.insert(run);

    await bootstrapExecutor.execute(run, definition, WorkflowContext(variables: const {'PROJECT': 'my-project'}));

    expect(capturedBaseRef, isEmpty);
  });

  test('artifact commit stages path outputs from the producing task worktree', () async {
    final projectDir = Directory(p.join(h.tempDir.path, 'projects', 'my-project'))..createSync(recursive: true);
    final worktreeDir = Directory(p.join(h.tempDir.path, 'worktree'));

    ProcessResult runGit(String workingDir, List<String> args) {
      final result = Process.runSync('git', args, workingDirectory: workingDir);
      if (result.exitCode != 0) {
        fail('git ${args.join(' ')} failed in $workingDir: ${result.stderr}');
      }
      return result;
    }

    runGit(projectDir.path, ['init', '-b', 'main']);
    runGit(projectDir.path, ['config', 'user.name', 'Test User']);
    runGit(projectDir.path, ['config', 'user.email', 'test@example.com']);
    File(p.join(projectDir.path, 'README.md')).writeAsStringSync('# repo\n');
    runGit(projectDir.path, ['add', 'README.md']);
    runGit(projectDir.path, ['commit', '-m', 'initial']);
    runGit(projectDir.path, ['worktree', 'add', worktreeDir.path, '-b', 'dartclaw/workflow/run-1', 'main']);

    final definition = WorkflowDefinition(
      name: 'artifact-commit',
      description: 'Commits produced path artifacts',
      project: '{{PROJECT}}',
      gitStrategy: const WorkflowGitStrategy(
        artifacts: WorkflowGitArtifactsStrategy(commit: true, commitMessage: 'workflow artifacts {{runId}}'),
      ),
      variables: const {'PROJECT': WorkflowVariable(required: false)},
      steps: const [
        WorkflowStep(
          id: 'spec',
          name: 'Spec',
          outputs: {'spec_path': OutputConfig(format: OutputFormat.path)},
          prompts: ['Write spec'],
        ),
      ],
    );

    final run = WorkflowRun(
      id: 'run-1',
      definitionName: definition.name,
      status: WorkflowRunStatus.running,
      startedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      variablesJson: const {'PROJECT': 'my-project'},
      definitionJson: definition.toJson(),
    );
    await h.repository.insert(run);

    final context = WorkflowContext(variables: const {'PROJECT': 'my-project'});

    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      final outputPath = p.join(worktreeDir.path, 'docs', 'specs', 'test.md');
      File(outputPath).parent.createSync(recursive: true);
      File(outputPath).writeAsStringSync('# test\n');
      final task = await h.taskService.get(e.taskId);
      expect(task, isNotNull);
      final session = await h.sessionService.createSession(type: SessionType.task);
      await h.taskService.updateFields(
        task!.id,
        sessionId: session.id,
        worktreeJson: {
          'path': worktreeDir.path,
          'branch': 'dartclaw/workflow/run-1',
          'createdAt': DateTime.now().toIso8601String(),
        },
      );
      await h.seedDeclaredOutputs(e.taskId, {'spec_path': 'docs/specs/test.md'});
      await h.completeTask(e.taskId);
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    final logResult = runGit(worktreeDir.path, ['log', '-1', '--pretty=%s']);
    expect((logResult.stdout as String).trim(), 'workflow artifacts run-1');
    final showResult = runGit(worktreeDir.path, ['show', 'HEAD:docs/specs/test.md']);
    expect(showResult.stdout, contains('# test'));
  });

  test('artifact commit resolves localPath projects without relying on dataDir/projects', () async {
    final projectDir = Directory(p.join(h.tempDir.path, 'named-local-project'))..createSync(recursive: true);

    ProcessResult runGit(String workingDir, List<String> args) {
      final result = Process.runSync('git', args, workingDirectory: workingDir);
      if (result.exitCode != 0) {
        fail('git ${args.join(' ')} failed in $workingDir: ${result.stderr}');
      }
      return result;
    }

    runGit(projectDir.path, ['init', '-b', 'main']);
    runGit(projectDir.path, ['config', 'user.name', 'Test User']);
    runGit(projectDir.path, ['config', 'user.email', 'test@example.com']);
    File(p.join(projectDir.path, 'README.md')).writeAsStringSync('# local repo\n');
    runGit(projectDir.path, ['add', 'README.md']);
    runGit(projectDir.path, ['commit', '-m', 'initial']);

    final projectService = FakeProjectService(
      projects: [
        Project(
          id: 'my-project',
          name: 'My Project',
          remoteUrl: '',
          localPath: projectDir.path,
          defaultBranch: 'main',
          status: ProjectStatus.ready,
          createdAt: DateTime.parse('2026-03-24T10:00:00Z'),
        ),
      ],
    );

    final localPathExecutor = h.makeExecutor(projectService: projectService);

    final definition = WorkflowDefinition(
      name: 'artifact-commit-local-path',
      description: 'Commits artifacts in named localPath projects',
      project: '{{PROJECT}}',
      gitStrategy: const WorkflowGitStrategy(
        artifacts: WorkflowGitArtifactsStrategy(commit: true, commitMessage: 'workflow artifacts {{runId}}'),
      ),
      variables: const {'PROJECT': WorkflowVariable(required: false)},
      steps: const [
        WorkflowStep(
          id: 'spec',
          name: 'Spec',
          outputs: {'spec_path': OutputConfig(format: OutputFormat.path)},
          prompts: ['Write spec'],
        ),
      ],
    );

    final run = WorkflowRun(
      id: 'run-local-path',
      definitionName: definition.name,
      status: WorkflowRunStatus.running,
      startedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      variablesJson: const {'PROJECT': 'my-project'},
      definitionJson: definition.toJson(),
    );
    await h.repository.insert(run);

    final context = WorkflowContext(variables: const {'PROJECT': 'my-project'});
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      final outputPath = p.join(projectDir.path, 'docs', 'specs', 'test.md');
      File(outputPath).parent.createSync(recursive: true);
      File(outputPath).writeAsStringSync('# local path test\n');
      final session = await h.sessionService.createSession(type: SessionType.task);
      await h.taskService.updateFields(e.taskId, sessionId: session.id, worktreeJson: {'path': projectDir.path});
      await h.seedDeclaredOutputs(e.taskId, {'spec_path': 'docs/specs/test.md'});
      await h.completeTask(e.taskId);
    });

    await localPathExecutor.execute(run, definition, context);
    await sub.cancel();

    final logResult = runGit(projectDir.path, ['log', '-1', '--pretty=%s']);
    expect((logResult.stdout as String).trim(), 'workflow artifacts run-local-path');
    final showResult = runGit(projectDir.path, ['show', 'HEAD:docs/specs/test.md']);
    expect(showResult.stdout, contains('# local path test'));
  });

  test('path output validation falls back to workflow project localPath', () async {
    final projectDir = Directory(p.join(h.tempDir.path, 'active-root-project'))..createSync(recursive: true);
    File(p.join(projectDir.path, 'dev/specs/demo/fis/s01-story.md'))
      ..createSync(recursive: true)
      ..writeAsStringSync('# Story\n\n## Scope\n');
    final projectService = FakeProjectService(
      projects: [
        Project(
          id: 'my-project',
          name: 'My Project',
          remoteUrl: '',
          localPath: projectDir.path,
          defaultBranch: 'main',
          status: ProjectStatus.ready,
          createdAt: DateTime.parse('2026-03-24T10:00:00Z'),
        ),
      ],
    );
    final executor = h.makeExecutor(projectService: projectService);
    final definition = WorkflowDefinition(
      name: 'active-root-fallback',
      description: 'Active root fallback workflow',
      project: '{{PROJECT}}',
      variables: const {'PROJECT': WorkflowVariable(required: false)},
      steps: const [
        WorkflowStep(
          id: 'classify-input',
          name: 'Classify Input',
          skill: 'dartclaw:discover-andthen-plan',
          prompts: ['detect'],
          allowedTools: ['file_read'],
          outputs: {'input_source': OutputConfig(), 'input_path': OutputConfig()},
        ),
      ],
    );
    final run = h.makeRun(definition).copyWith(variablesJson: const {'PROJECT': 'my-project'});
    await h.repository.insert(run);
    final context = WorkflowContext(
      variables: const {'PROJECT': 'my-project', 'FEATURE': 'dev/specs/demo/fis/s01-story.md'},
    );
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      final session = await h.sessionService.createSession(type: SessionType.task);
      await h.taskService.updateFields(e.taskId, sessionId: session.id);
      await h.seedDeclaredOutputs(e.taskId, {
        'input_source': 'existing',
        'input_path': 'dev/specs/demo/fis/s01-story.md',
      });
      await h.completeTask(e.taskId);
    });

    await executor.execute(run, definition, context);
    await sub.cancel();

    final finalRun = await h.repository.getById(run.id);
    expect(finalRun?.status, WorkflowRunStatus.completed, reason: finalRun?.errorMessage);
    expect(context['input_path'], 'dev/specs/demo/fis/s01-story.md');
  });

  test('discovery validation falls back to the normalized default workspace root', () async {
    final repoDir = Directory(p.join(h.tempDir.path, 'default-root-repo'))..createSync(recursive: true);
    final outputs = seedDiscoverPlanOutputs(repoDir);
    final executor = h.makeExecutor(defaultWorkspaceRoot: p.join(repoDir.path, '.'));
    final definition = discoverPlanDefinition();
    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();
    final sub = completeDiscoverPlanWith(outputs);

    await executor.execute(run, definition, context);
    await sub.cancel();

    final finalRun = await h.repository.getById(run.id);
    expect(finalRun?.status, WorkflowRunStatus.completed, reason: finalRun?.errorMessage);
    expect(context['prd'], 'docs/specs/demo/prd.md');
    final storySpecs = context['story_specs'] as Map<String, dynamic>;
    final items = storySpecs['items'] as List;
    expect(items.single, containsPair('spec_path', 'docs/specs/demo/fis/s01.md'));
  });

  test('project template with an unset optional PROJECT binds no project instead of failing', () async {
    // Standalone/inline shape: `project: {{PROJECT}}` but PROJECT is optional and
    // never supplied. A path-emitting discovery step triggers project binding;
    // the template must resolve to "no project" rather than throwing
    // "Template references undefined variable: {{PROJECT}}" (the step-1 abort).
    final repoDir = Directory(p.join(h.tempDir.path, 'unset-project-repo'))..createSync(recursive: true);
    final outputs = seedDiscoverPlanOutputs(repoDir);
    final executor = h.makeExecutor(defaultWorkspaceRoot: repoDir.path);
    final definition = discoverPlanDefinition(project: '{{PROJECT}}');
    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();
    final sub = completeDiscoverPlanWith(outputs);

    await executor.execute(run, definition, context);
    await sub.cancel();

    final finalRun = await h.repository.getById(run.id);
    expect(finalRun?.status, WorkflowRunStatus.completed, reason: finalRun?.errorMessage);
    expect(context['prd'], 'docs/specs/demo/prd.md');
  });

  test('explicit workflow project localPath wins over the default workspace root', () async {
    final defaultRoot = Directory(p.join(h.tempDir.path, 'default-root-unused'))..createSync(recursive: true);
    final projectDir = Directory(p.join(h.tempDir.path, 'active-root-project-plan'))..createSync(recursive: true);
    final outputs = seedDiscoverPlanOutputs(projectDir);
    final projectService = FakeProjectService(
      projects: [
        Project(
          id: 'my-project',
          name: 'My Project',
          remoteUrl: '',
          localPath: projectDir.path,
          defaultBranch: 'main',
          status: ProjectStatus.ready,
          createdAt: DateTime.parse('2026-03-24T10:00:00Z'),
        ),
      ],
    );
    final executor = h.makeExecutor(projectService: projectService, defaultWorkspaceRoot: defaultRoot.path);
    final definition = discoverPlanDefinition(project: '{{PROJECT}}');
    final run = h.makeRun(definition).copyWith(variablesJson: const {'PROJECT': 'my-project'});
    await h.repository.insert(run);
    final context = WorkflowContext(variables: const {'PROJECT': 'my-project'});
    final sub = completeDiscoverPlanWith(outputs);

    await executor.execute(run, definition, context);
    await sub.cancel();

    final finalRun = await h.repository.getById(run.id);
    expect(finalRun?.status, WorkflowRunStatus.completed, reason: finalRun?.errorMessage);
    expect(context['prd'], 'docs/specs/demo/prd.md');
    // Two lookups: active-root resolution at startup + the artifact committer at
    // completion (story_specs is an artifact producer). Both must resolve the
    // explicit project, never the defaultWorkspaceRoot. Pinning the exact pair
    // proves the startup resolution ran — the committer lookup alone would not.
    expect(projectService.getCalls, ['my-project', 'my-project']);
  });

  test('workflow worktree root wins over the default workspace root', () async {
    final defaultRoot = Directory(p.join(h.tempDir.path, 'default-root-unused-worktree'))..createSync(recursive: true);
    final worktreeDir = Directory(p.join(h.tempDir.path, 'active-root-worktree'))..createSync(recursive: true);
    final outputs = seedDiscoverPlanOutputs(worktreeDir);
    final executor = h.makeExecutor(defaultWorkspaceRoot: defaultRoot.path);
    final definition = discoverPlanDefinition();
    final run = h
        .makeRun(definition)
        .copyWith(
          workflowWorktree: WorkflowWorktreeBinding(
            key: 'shared',
            path: worktreeDir.path,
            branch: 'dartclaw/workflow/run-1/integration',
            workflowRunId: 'run-1',
          ),
        );
    await h.repository.insert(run);
    final context = WorkflowContext();
    final sub = completeDiscoverPlanWith(outputs);

    await executor.execute(run, definition, context);
    await sub.cancel();

    final finalRun = await h.repository.getById(run.id);
    expect(finalRun?.status, WorkflowRunStatus.completed);
    expect(context['prd'], 'docs/specs/demo/prd.md');
  });

  // The active workspace root is resolved for any step emitting `story_specs`
  // (`_emitsStorySpecs`); it is resolved once at startup and stays stable even
  // if the project's localPath changes mid-run. Skill name no longer gates this
  // (ADR-041).
  test('active workspace root is stable after workflow startup', () async {
    final initialProjectDir = Directory(p.join(h.tempDir.path, 'active-root-initial'))..createSync(recursive: true);
    final changedProjectDir = Directory(p.join(h.tempDir.path, 'active-root-changed'))..createSync(recursive: true);
    File(p.join(initialProjectDir.path, 'dev/specs/demo/fis/s01-story.md'))
      ..createSync(recursive: true)
      ..writeAsStringSync('# Story\n\n## Scope\n');
    final initialProject = Project(
      id: 'my-project',
      name: 'My Project',
      remoteUrl: '',
      localPath: initialProjectDir.path,
      defaultBranch: 'main',
      status: ProjectStatus.ready,
      createdAt: DateTime.parse('2026-03-24T10:00:00Z'),
    );
    final projectService = FakeProjectService(projects: [initialProject]);
    final executor = h.makeExecutor(projectService: projectService);
    final definition = WorkflowDefinition(
      name: 'active-root-stable',
      description: 'Stable active root workflow',
      project: '{{PROJECT}}',
      variables: const {'PROJECT': WorkflowVariable(required: false)},
      steps: const [
        WorkflowStep(
          id: 'discover-plan-state',
          name: 'Discover Plan State',
          skill: 'discovery-skill',
          prompts: ['discover'],
          allowedTools: ['file_read'],
          outputs: {'story_specs': OutputConfig(format: OutputFormat.json, schema: 'story_specs')},
        ),
      ],
    );
    final run = h.makeRun(definition).copyWith(variablesJson: const {'PROJECT': 'my-project'});
    await h.repository.insert(run);
    final context = WorkflowContext(variables: const {'PROJECT': 'my-project'});
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      projectService.seed(initialProject.copyWith(localPath: changedProjectDir.path));
      final session = await h.sessionService.createSession(type: SessionType.task);
      await h.taskService.updateFields(e.taskId, sessionId: session.id);
      await h.seedDeclaredOutputs(e.taskId, {
        'story_specs': {
          'items': [
            {'id': 'S01', 'title': 'One', 'spec_path': 'dev/specs/demo/fis/s01-story.md', 'dependencies': <String>[]},
          ],
        },
      });
      await h.completeTask(e.taskId);
    });

    await executor.execute(run, definition, context);
    await sub.cancel();

    final finalRun = await h.repository.getById(run.id);
    expect(finalRun?.status, WorkflowRunStatus.completed);
    // The active root resolved at startup stays stable: validation accepts the
    // spec_path that exists only under the initial localPath even though the
    // project's localPath was changed mid-run. Both project lookups (startup
    // active-root + completion artifact committer) still target the same id;
    // pinning the exact pair proves the startup resolution ran.
    expect(projectService.getCalls, ['my-project', 'my-project']);
  });

  // S02-C / OC05 (ADR-041): with no active workspace root the generic validator
  // does containment-only and skips existence — a safe relative spec_path that is
  // missing on disk no longer fails the run, while an escaping path is still
  // rejected on containment. No run-level fail-closed guard fires.
  WorkflowDefinition noRootStorySpecsDefinition() => const WorkflowDefinition(
    name: 'missing-active-root',
    description: 'Missing active root workflow',
    steps: [
      WorkflowStep(
        id: 'discover-plan-state',
        name: 'Discover Plan State',
        skill: 'discovery-skill',
        prompts: ['discover'],
        allowedTools: ['file_read'],
        outputs: {'story_specs': OutputConfig(format: OutputFormat.json, schema: 'story_specs')},
      ),
    ],
  );

  StreamSubscription<TaskStatusChangedEvent> completeStorySpecsWith(String specPath) {
    return h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((e) async {
      final session = await h.sessionService.createSession(type: SessionType.task);
      await h.taskService.updateFields(e.taskId, sessionId: session.id);
      await h.seedDeclaredOutputs(e.taskId, {
        'story_specs': {
          'items': [
            {'id': 'S01', 'title': 'One', 'spec_path': specPath, 'dependencies': <String>[]},
          ],
        },
      });
      await h.completeTask(e.taskId);
    });
  }

  test('story_specs with no active workspace root accepts a safe relative missing path', () async {
    final definition = noRootStorySpecsDefinition();
    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();
    final sub = completeStorySpecsWith('dev/specs/demo/fis/s01-story.md');

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    final finalRun = await h.repository.getById(run.id);
    expect(finalRun?.status, WorkflowRunStatus.completed);
  });

  test('story_specs with no active workspace root rejects an escaping path', () async {
    final definition = noRootStorySpecsDefinition();
    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();
    final sub = completeStorySpecsWith('../escape/s01-story.md');

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    final finalRun = await h.repository.getById(run.id);
    expect(finalRun?.status, WorkflowRunStatus.failed);
    expect(finalRun?.errorMessage, contains('parent traversal'));
  });

  test('step failure pauses workflow', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'step1', name: 'Step 1', prompts: ['Do step 1']),
        const WorkflowStep(id: 'step2', name: 'Step 2', prompts: ['Do step 2']),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    var stepCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      stepCount++;
      if (stepCount == 1) {
        await h.completeTask(e.taskId, status: TaskStatus.failed);
      } else {
        await h.completeTask(e.taskId);
      }
    });

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    expect(stepCount, equals(1));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.failed));
    expect(finalRun?.errorMessage, contains('step1'));
  });

  test('cancelled plain step pauses without advancing and resume re-runs it', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'step1', name: 'Step 1', prompts: ['Do step 1']),
        const WorkflowStep(id: 'step2', name: 'Step 2', prompts: ['Do step 2']),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);

    var cancelNext = true;
    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      taskCount++;
      if (cancelNext) {
        cancelNext = false;
        await h.completeTask(e.taskId, status: TaskStatus.cancelled);
      } else {
        await h.completeTask(e.taskId);
      }
    });

    await h.executor.execute(run, definition, WorkflowContext());

    final pausedRun = await h.repository.getById('run-1');
    expect(pausedRun?.status, equals(WorkflowRunStatus.paused));
    expect(pausedRun?.currentStepIndex, equals(0), reason: 'the interrupted step stays the resume target');
    // The pause reason distinguishes a teardown interruption from an approval hold.
    expect(
      pausedRun?.errorMessage,
      "Step 'step1' was interrupted by task cancellation; resume re-runs it from its checkpoint.",
    );
    expect(taskCount, equals(1));

    // Resume from the persisted state: the interrupted step re-runs, then the next step.
    final resumedRun = pausedRun!.copyWith(
      status: WorkflowRunStatus.running,
      errorMessage: null,
      updatedAt: DateTime.now(),
    );
    await h.repository.update(resumedRun);
    final resumedContext = WorkflowContext.fromJson(
      Map<String, dynamic>.from(jsonDecode(jsonEncode(resumedRun.contextJson)) as Map),
    );
    await h.executor.execute(resumedRun, definition, resumedContext, startFromStepIndex: resumedRun.currentStepIndex);
    await sub.cancel();

    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
    expect(taskCount, equals(3), reason: 'resume re-dispatches step1, then step2');
  });

  test('workflow task config always uses auto-accept review mode', () async {
    Future<String?> captureReviewMode(WorkflowStep step, {TaskStatus completionStatus = TaskStatus.accepted}) async {
      final definition = WorkflowDefinition(
        name: 'review-mode-${step.id}',
        description: 'Review mode capture',
        steps: [step],
      );
      final run = h.makeRun(definition).copyWith(id: 'run-${step.id}');
      await h.repository.insert(run);
      final context = WorkflowContext();
      final modeCompleter = Completer<String?>();

      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        final task = await h.taskService.get(e.taskId);
        if (task != null && !modeCompleter.isCompleted) {
          modeCompleter.complete(task.configJson['reviewMode'] as String?);
        }
        try {
          await h.taskService.transition(e.taskId, TaskStatus.running, trigger: 'test');
        } on StateError {
          // Already running.
        }
        if (completionStatus == TaskStatus.accepted) {
          await h.taskService.transition(e.taskId, TaskStatus.accepted, trigger: 'test');
        } else {
          await h.taskService.transition(e.taskId, completionStatus, trigger: 'test');
        }
      });

      await h.executor.execute(run, definition, context);
      await sub.cancel();
      return modeCompleter.future;
    }

    expect(
      await captureReviewMode(const WorkflowStep(id: 'default-step', name: 'Default Step', prompts: ['Implement'])),
      'auto-accept',
    );
  });

  test('workflow-level project does not bind read-only steps without project_index context', () async {
    const definition = WorkflowDefinition(
      name: 'workflow-project-analysis-unbound',
      description: 'Read-only workflow steps should not bind workflow-level project ids.',
      project: '{{PROJECT}}',
      steps: [
        WorkflowStep(id: 'review', name: 'Review', allowedTools: ['file_read'], prompts: ['Review the repo']),
      ],
    );

    final task = await h.executeAndCaptureSingleTask(
      definition: definition,
      context: WorkflowContext(variables: const {'PROJECT': 'demo-project'}),
      runId: 'run-analysis-unbound',
    );

    expect(task.projectId, isNull);
    expect(task.configJson['needsWorktree'], isFalse);
  });

  test('workflow-level project does not bind retired project_index read-only steps', () async {
    const definition = WorkflowDefinition(
      name: 'workflow-project-readonly-bound',
      description: 'Retired project_index inputs do not imply workflow project binding.',
      project: '{{PROJECT}}',
      steps: [
        WorkflowStep(
          id: 'review',
          name: 'Review',
          allowedTools: ['file_read'],
          inputs: ['project_index'],
          prompts: ['Review the generated plan'],
        ),
      ],
    );

    final task = await h.executeAndCaptureSingleTask(
      definition: definition,
      context: WorkflowContext(
        variables: const {'PROJECT': 'demo-project'},
        data: const {
          'project_index': {'project_root': '/repo/demo-project'},
        },
      ),
      runId: 'run-readonly-bound',
    );

    expect(task.projectId, isNull);
    expect(task.configJson['needsWorktree'], isFalse);
  });

  test('workflow-level project still binds neutral agent steps without an explicit tool allowlist', () async {
    const definition = WorkflowDefinition(
      name: 'workflow-project-agent-bound',
      description: 'Neutral agent steps bind the workflow project.',
      project: '{{PROJECT}}',
      steps: [
        WorkflowStep(id: 'implement', name: 'Implement', prompts: ['Implement the change']),
      ],
    );

    final task = await h.executeAndCaptureSingleTask(
      definition: definition,
      context: WorkflowContext(variables: const {'PROJECT': 'demo-project'}),
      runId: 'run-agent-bound',
    );

    expect(task.projectId, 'demo-project');
    expect(task.configJson['needsWorktree'], isTrue);
  });

  test('workflow-level project binds project_index agent steps', () async {
    const definition = WorkflowDefinition(
      name: 'workflow-project-index-bound',
      description: 'Workflow project binding is declared once at workflow level.',
      project: '{{PROJECT}}',
      steps: [
        WorkflowStep(id: 'review', name: 'Review', inputs: ['project_index'], prompts: ['Review the repo']),
      ],
    );

    final task = await h.executeAndCaptureSingleTask(
      definition: definition,
      context: WorkflowContext(
        variables: const {'PROJECT': 'code-project'},
        data: const {
          'project_index': {'project_root': '/repo/code-project'},
        },
      ),
      runId: 'run-project-index-bound',
    );

    expect(task.projectId, 'code-project');
    expect(task.configJson['needsWorktree'], isTrue);
  });

  test('cancellation token stops execution between steps', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'step1', name: 'Step 1', prompts: ['Do step 1']),
        const WorkflowStep(id: 'step2', name: 'Step 2', prompts: ['Do step 2']),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    var stepCount = 0;
    var cancelled = false;
    final sub = completeQueuedTasks(
      beforeComplete: (_) async {
        stepCount++;
        cancelled = true;
      },
    );

    await h.executor.execute(run, definition, context, isCancelled: () => cancelled);
    await sub.cancel();

    expect(stepCount, equals(1));
  });

  test('workflow budget exceeded pauses workflow before next step', () async {
    final definition = h.makeDefinition(
      maxTokens: 1000,
      steps: [
        const WorkflowStep(id: 'step1', name: 'Step 1', prompts: ['Do step 1']),
        const WorkflowStep(id: 'step2', name: 'Step 2', prompts: ['Do step 2']),
      ],
    );

    var run = h.makeRun(definition);
    run = run.copyWith(totalTokens: 1000);
    await h.repository.insert(run);
    final context = WorkflowContext();

    var stepCount = 0;
    final sub = completeQueuedTasks(
      beforeComplete: (_) async {
        stepCount++;
      },
    );

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    expect(stepCount, lessThanOrEqualTo(1));
    final finalRun = await h.repository.getById('run-1');
    expect(finalRun?.status, equals(WorkflowRunStatus.failed));
    expect(finalRun?.errorMessage, contains('budget'));
  });

  test('automatic metadata keys set after step completes', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'step1', name: 'Step 1', prompts: ['Do step 1']),
      ],
    );

    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    final sub = completeQueuedTasks(
      beforeComplete: (e) async {
        final session = await h.sessionService.createSession(type: SessionType.task);
        await h.taskService.updateFields(e.taskId, sessionId: session.id);
        await h.seedTaskUsage(e.taskId, session.id, 0);
      },
    );

    await h.executor.execute(run, definition, context);
    await sub.cancel();

    expect(context['step1.status'], equals('accepted'));
    expect(context['step1.tokenCount'], isNotNull);
  });

  test('WorkflowRunStatusChangedEvent fired on completion', () async {
    final definition = h.makeDefinition();
    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    final statusEvents = <WorkflowRunStatusChangedEvent>[];
    final statusSub = h.eventBus.on<WorkflowRunStatusChangedEvent>().listen(statusEvents.add);

    final sub = completeQueuedTasks();

    await h.executor.execute(run, definition, context);
    await sub.cancel();
    await statusSub.cancel();

    expect(statusEvents, isNotEmpty);
    expect(statusEvents.last.newStatus, equals(WorkflowRunStatus.completed));
  });

  test('WorkflowStepCompletedEvent fired after each step', () async {
    final definition = h.makeDefinition(
      steps: [
        const WorkflowStep(id: 'step1', name: 'Step 1', prompts: ['Do step 1']),
        const WorkflowStep(id: 'step2', name: 'Step 2', prompts: ['Do step 2']),
      ],
    );
    final run = h.makeRun(definition);
    await h.repository.insert(run);
    final context = WorkflowContext();

    final stepEvents = <WorkflowStepCompletedEvent>[];
    final stepSub = h.eventBus.on<WorkflowStepCompletedEvent>().listen(stepEvents.add);

    final sub = completeQueuedTasks();

    await h.executor.execute(run, definition, context);
    await sub.cancel();
    await stepSub.cancel();

    expect(stepEvents.length, equals(2));
    expect(stepEvents[0].stepId, equals('step1'));
    expect(stepEvents[1].stepId, equals('step2'));
  });
}
