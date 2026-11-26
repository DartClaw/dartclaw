import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        DatabaseWorkflowRunRepository,
        WorkflowExecutionCursor,
        WorkflowRun,
        WorkflowRunOrigin,
        WorkflowWorktreeBinding;
import 'package:test/test.dart';

import 'database_backend_contract.dart';

final _instant = DateTime.parse('2026-09-09T10:11:12.000Z');

void repositoryContractGroups(ContractBackend Function() current) {
  group('[contract:repository.task] production repository', () {
    test('round-trips a task and artifact', () async {
      final repository = DatabaseTaskRepository(current().backend);
      final task = _task();
      await repository.insert(task);
      expect((await repository.getById(task.id))?.toJson(), task.toJson());
      final artifact = TaskArtifact(
        id: 'artifact-1',
        taskId: task.id,
        name: 'report',
        kind: ArtifactKind.document,
        path: 'reports/result.txt',
        createdAt: _instant,
      );
      await repository.insertArtifact(artifact);
      expect((await repository.getArtifactById(artifact.id))?.toJson(), artifact.toJson());
      await repository.dispose();
    });

    test('merges task config atomically while preserving disjoint and nested keys', () async {
      final repository = DatabaseTaskRepository(current().backend);
      final task = _task(
        id: 'task-merge',
        configJson: const {
          'first': 1,
          'nested': {'keep': true, 'replace': 'old'},
          'remove': 'old',
        },
      );
      await repository.insert(task);

      expect(
        await repository.mergeConfigJsonIfStatus(task.id, const {
          'nested': {'replace': 'new', 'added': 2},
          'remove': null,
        }, expectedStatus: TaskStatus.queued),
        isTrue,
      );
      expect(
        await Future.wait([
          repository.mergeConfigJsonIfStatus(task.id, const {'second': 2}, expectedStatus: TaskStatus.queued),
          repository.mergeConfigJsonIfStatus(task.id, const {'third': 3}, expectedStatus: TaskStatus.queued),
        ]),
        everyElement(isTrue),
      );
      expect((await repository.getById(task.id))!.configJson, {
        'first': 1,
        'nested': {'keep': true, 'replace': 'new', 'added': 2},
        'second': 2,
        'third': 3,
      });
      expect(
        await repository.mergeConfigJsonIfStatus(task.id, const {'blocked': true}, expectedStatus: TaskStatus.running),
        isFalse,
      );
      expect((await repository.getById(task.id))!.configJson.containsKey('blocked'), isFalse);
    });
  });

  group('[contract:repository.goal] production repository', () {
    test('round-trips the complete goal value', () async {
      final repository = DatabaseGoalRepository(current().backend);
      final goal = Goal(
        id: 'goal-1',
        title: 'Portable goal',
        parentGoalId: 'root',
        mission: 'Prove backend parity',
        createdAt: _instant,
        maxTokens: 4096,
      );
      await repository.insert(goal);
      expect((await repository.getById(goal.id))?.toJson(), goal.toJson());
      await repository.dispose();
    });
  });

  group('[contract:repository.agent_execution] production repository', () {
    test('round-trips scalar and timestamp fields', () async {
      final repository = DatabaseAgentExecutionRepository(current().backend);
      const id = 'execution-1';
      final execution = AgentExecution(
        id: id,
        sessionId: 'session-1',
        provider: 'codex',
        model: 'contract-model',
        budgetTokens: 1234,
        startedAt: _instant,
      );
      await repository.create(execution);
      expect(await repository.get(id), execution);
      final row = (await current().backend.query(
        'SELECT started_at, budget_tokens FROM agent_executions WHERE id = ?',
        [id],
      )).single;
      expect(row['started_at'], _instant.toIso8601String());
      expect(row['budget_tokens'], 1234);
    });
  });

  group('[contract:repository.workflow_step_execution] production repository', () {
    test('round-trips the workflow link', () async {
      final backend = current().backend;
      final agentRepository = DatabaseAgentExecutionRepository(backend);
      await agentRepository.create(AgentExecution(id: 'step-agent', startedAt: _instant));
      final taskRepository = DatabaseTaskRepository(backend);
      await taskRepository.insert(_task(id: 'step-task', agentExecutionId: 'step-agent'));
      final repository = DatabaseWorkflowStepExecutionRepository(backend);
      const execution = WorkflowStepExecution(
        taskId: 'step-task',
        agentExecutionId: 'step-agent',
        workflowRunId: 'run-1',
        stepIndex: 2,
        stepId: 'verify',
        stepType: 'command',
        structuredOutputJson: '{"ok":true}',
      );
      await repository.create(execution);
      expect((await repository.getByTaskId(execution.taskId))?.toJson(), execution.toJson());
      await taskRepository.dispose();
    });
  });

  group('[contract:repository.workflow_run] production repository', () {
    test('control transitions preserve progress and reject stale executor completion', () async {
      final repository = DatabaseWorkflowRunRepository(current().backend);
      final run = WorkflowRun(
        id: 'controlled-run',
        definitionName: 'contract',
        status: WorkflowRunStatus.running,
        startedAt: _instant,
        updatedAt: _instant,
        currentStepIndex: 4,
        totalTokens: 321,
      );
      await repository.insert(run);
      final paused = await repository.transitionStatus(
        run.id,
        expectedStatus: WorkflowRunStatus.running,
        status: WorkflowRunStatus.paused,
      );
      expect(paused?.currentStepIndex, 4);
      expect(paused?.totalTokens, 321);
      expect(
        await repository.update(
          run.copyWith(status: WorkflowRunStatus.completed),
          expectedStatus: WorkflowRunStatus.running,
        ),
        isFalse,
      );
      expect((await repository.getById(run.id))?.status, WorkflowRunStatus.paused);
      final resolved = paused!.copyWith(
        contextJson: const {'approval': 'approved'},
        updatedAt: paused.updatedAt.add(const Duration(microseconds: 1)),
      );
      expect(
        await repository.update(resolved, expectedStatus: paused.status, expectedUpdatedAt: paused.updatedAt),
        isTrue,
      );
      expect(
        await repository.update(paused, expectedStatus: paused.status, expectedUpdatedAt: paused.updatedAt),
        isFalse,
      );
    });

    test('round-trips workflow state from the workflow package', () async {
      final repository = DatabaseWorkflowRunRepository(current().backend);
      final run = WorkflowRun(
        id: 'run-1',
        definitionName: 'contract',
        status: WorkflowRunStatus.failed,
        contextJson: const {
          'subject': 'storage',
          'attempt': 2,
          'flags': ['portable'],
          // The approval interaction rides the run's context, so it must survive a backend round trip.
          '_approval.interaction': {
            'stepId': 'gate',
            'nonce': '0123456789abcdef0123456789abcdef',
            'issuedAt': '2026-10-07T07:00:00.000Z',
            'post': {'channelType': 'slack', 'recipientId': 'C1', 'messageId': '1700.01'},
            'resolution': {'approved': true, 'source': 'button', 'senderId': 'U1', 'at': '2026-10-07T07:05:00.000Z'},
          },
        },
        variablesJson: const {'ENGINE': 'portable', 'REGION': 'local'},
        startedAt: _instant,
        updatedAt: _instant.add(const Duration(minutes: 1)),
        completedAt: _instant.add(const Duration(minutes: 2)),
        errorMessage: 'contract failure',
        totalTokens: 321,
        currentStepIndex: 4,
        definitionJson: const {
          'name': 'contract',
          'steps': [
            {'id': 'search', 'type': 'agent'},
          ],
        },
        executionCursor: WorkflowExecutionCursor.foreach(
          stepId: 'search',
          stepIndex: 4,
          totalItems: 3,
          completedIndices: const [0],
          failedIndices: const [1],
          cancelledIndices: const [2],
          resultSlots: const [
            {'ok': true},
            null,
            null,
          ],
          completedSubStepIdsByIndex: const {
            0: ['collect'],
          },
        ),
        workflowWorktrees: const [
          WorkflowWorktreeBinding(
            key: 'primary',
            path: '/contract/worktree',
            branch: 'contract/run-1',
            workflowRunId: 'run-1',
          ),
        ],
      );
      await repository.insert(run);
      expect((await repository.getById(run.id))?.toJson(), run.toJson());

      final incomplete = run.copyWith(totalTokens: 12, tokenUsageComplete: false);
      await repository.update(incomplete);
      final reloaded = await repository.getById(run.id);
      expect(reloaded?.totalTokens, 12);
      expect(reloaded?.tokenUsageComplete, isFalse);
      expect(reloaded?.contextJson, run.contextJson);
    });

    test('run origin is written once, survives every update path, and a NULL column reads as unknown', () async {
      final repository = DatabaseWorkflowRunRepository(current().backend);
      const origin = WorkflowRunOrigin(
        surface: 'googlechat',
        channelType: 'googlechat',
        recipientId: 'spaces/AAA',
        threadId: 'spaces/AAA/threads/T1',
        sessionKey: 'agent:main:group:googlechat:spaces%2FAAA',
        senderId: 'users/42',
      );
      final run = WorkflowRun(
        id: 'origin-run',
        definitionName: 'contract',
        status: WorkflowRunStatus.running,
        startedAt: _instant,
        updatedAt: _instant,
        origin: origin,
      );
      await repository.insert(run);
      expect((await repository.getById(run.id))?.origin, origin);

      final foreign = WorkflowRun(
        id: run.id,
        definitionName: run.definitionName,
        status: WorkflowRunStatus.running,
        startedAt: _instant,
        updatedAt: _instant.add(const Duration(minutes: 1)),
        origin: const WorkflowRunOrigin(surface: 'api'),
      );
      expect(await repository.update(foreign, expectedStatus: WorkflowRunStatus.running), isTrue);
      expect((await repository.getById(run.id))?.origin, origin);
      final paused = await repository.transitionStatus(
        run.id,
        expectedStatus: WorkflowRunStatus.running,
        status: WorkflowRunStatus.paused,
      );
      expect(paused?.origin, origin);
      expect((await repository.list()).single.origin, origin);

      await current().backend.execute(
        "INSERT INTO workflow_runs (id, definition_name, status, started_at, updated_at) VALUES ('legacy', 'contract', 'completed', ?, ?)",
        [_instant.toIso8601String(), _instant.toIso8601String()],
      );
      expect((await repository.getById('legacy'))?.origin, WorkflowRunOrigin.unknown);
    });
  });

  group('[contract:repository.task_event] production service', () {
    test('round-trips event details', () async {
      final service = TaskEventService(current().backend);
      final event = TaskEvent(
        id: 'event-1',
        taskId: 'task-1',
        timestamp: _instant,
        kind: TaskEventKind.statusChanged,
        details: const {'from': 'draft', 'to': 'queued'},
      );
      await service.insert(event);
      expect((await service.listForTask(event.taskId)).single.toJson(), event.toJson());
    });
  });

  group('[contract:repository.turn_trace] production service', () {
    test('round-trips booleans as integers and timestamps as text', () async {
      final service = TurnTraceService(current().backend);
      final trace = TurnTrace(
        id: 'trace-1',
        sessionId: 'session-1',
        taskId: 'task-1',
        provider: 'codex',
        startedAt: _instant,
        endedAt: _instant.add(const Duration(seconds: 1)),
        inputTokens: 10,
        outputTokens: 5,
        isError: true,
        errorType: 'contract',
      );
      await service.insert(trace);
      expect(await service.getById(trace.id), trace);
      final row = (await current().backend.query('SELECT is_error, started_at FROM turns WHERE id = ?', [
        trace.id,
      ])).single;
      expect(row['is_error'], 1);
      expect(row['started_at'], _instant.toIso8601String());
      await service.dispose();
    });

    test('query summarizes the full filtered set, durations included', () async {
      final service = TurnTraceService(current().backend);
      for (final (id, seconds) in [('trace-a', 2), ('trace-b', 3), ('trace-other', 7)]) {
        await service.insert(
          TurnTrace(
            id: id,
            sessionId: id == 'trace-other' ? 'session-2' : 'session-1',
            startedAt: _instant,
            endedAt: _instant.add(Duration(seconds: seconds, milliseconds: 250)),
            inputTokens: 10,
            outputTokens: 5,
          ),
        );
      }

      final result = await service.query(sessionId: 'session-1', limit: 1);

      expect(result.traces, hasLength(1));
      expect(result.summary.traceCount, 2);
      expect(result.summary.totalInputTokens, 20);
      expect(result.summary.totalDurationMs, 5500);
      await service.dispose();
    });
  });

  group('[contract:repository.kg_fact] production service', () {
    test('round-trips the engine-assigned fact id', () async {
      final service = TemporalKnowledgeGraphService(current().backend);
      final id = await service.addFact(
        entity: 'DartClaw',
        predicate: 'supports',
        value: 'portable storage',
        validFrom: _instant.toIso8601String(),
        source: 'contract',
        owner: 'u-alpha',
      );
      final fact = await service.factById(id);
      expect(fact?.id, id);
      expect(fact?.entity, 'dartclaw');
      expect(fact?.predicate, 'supports');
      expect(fact?.value, 'portable storage');
      expect(fact?.owner, 'u-alpha');
    });
  });

  group('[contract:repository.review_feedback] production repository', () {
    final day1 = DateTime.utc(2026, 9, 1, 10);
    final day2 = DateTime.utc(2026, 9, 2, 10);
    final day3 = DateTime.utc(2026, 9, 3, 10);
    const admin = ReviewResolver(kind: ReviewResolverKind.admin, surface: 'web');
    const system = ReviewResolver(kind: ReviewResolverKind.system, surface: 'system');

    Future<ReviewFeedbackRepository> seeded() async {
      final repository = ReviewFeedbackRepository(current().backend);
      for (final row in [
        ReviewFeedback(
          id: 'f1',
          taskId: 't1',
          projectId: 'p1',
          resolution: ReviewFeedbackResolution.pushBack,
          text: 'Read the skills first',
          resolver: admin,
          createdAt: day1,
        ),
        ReviewFeedback(
          id: 'f2',
          taskId: 't1',
          projectId: 'p1',
          resolution: ReviewFeedbackResolution.accept,
          resolver: admin,
          createdAt: day2,
        ),
        ReviewFeedback(
          id: 'f3',
          taskId: 't2',
          projectId: 'p2',
          resolution: ReviewFeedbackResolution.reject,
          text: 'Wrong module',
          resolver: admin,
          createdAt: day2,
        ),
        ReviewFeedback(
          id: 'f4',
          taskId: 't3',
          runId: 'r1',
          projectId: 'p1',
          resolution: ReviewFeedbackResolution.accept,
          resolver: system,
          createdAt: day3,
        ),
        ReviewFeedback(
          id: 'f5',
          runId: 'r1',
          stepId: 'plan-approval',
          revision: 1,
          resolution: ReviewFeedbackResolution.approved,
          resolver: admin,
          createdAt: day3,
        ),
      ]) {
        await repository.append(row);
      }
      return repository;
    }

    Future<List<String>> ids(ReviewFeedbackRepository repository, ReviewFeedbackFilter filter) async =>
        (await repository.list(filter)).map((row) => row.id).toList();

    test('round-trips every field and reads createdAt back in UTC', () async {
      final repository = ReviewFeedbackRepository(current().backend);
      final row = ReviewFeedback(
        id: 'gate-1',
        taskId: 'task-1',
        runId: 'run-1',
        projectId: 'project-1',
        stepId: 'plan-approval',
        revision: 2,
        resolution: ReviewFeedbackResolution.changesRequested,
        text: 'Split the story',
        resolver: const ReviewResolver(
          kind: ReviewResolverKind.channel,
          surface: 'slack',
          id: 'U123',
          displayName: 'Ada',
        ),
        createdAt: DateTime.parse('2026-09-09T12:11:12.345678+02:00'),
      );
      await repository.append(row);

      final stored = (await repository.list(const ReviewFeedbackFilter())).single;
      expect(stored.toJson(), row.toJson());
      expect(stored.createdAt.isUtc, isTrue);
      expect(stored.createdAt, DateTime.utc(2026, 9, 9, 10, 11, 12, 345, 678));
      final raw = (await current().backend.query('SELECT created_at, resolution FROM review_feedback')).single;
      expect(raw, {'created_at': '2026-09-09T10:11:12.345678Z', 'resolution': 'changes_requested'});
    });

    test('refuses a row with neither a task nor a run', () {
      expect(
        () => ReviewFeedback(
          id: 'orphan',
          resolution: ReviewFeedbackResolution.accept,
          resolver: const ReviewResolver(kind: ReviewResolverKind.admin, surface: 'web'),
          createdAt: day1,
        ),
        throwsArgumentError,
      );
    });

    test('each filter returns exactly its rows, newest first with the id tie-break', () async {
      final repository = await seeded();

      expect(await ids(repository, const ReviewFeedbackFilter()), ['f5', 'f4', 'f3', 'f2', 'f1']);
      expect(await ids(repository, const ReviewFeedbackFilter(projectId: 'p1')), ['f4', 'f2', 'f1']);
      expect(await ids(repository, const ReviewFeedbackFilter(taskId: 't1')), ['f2', 'f1']);
      expect(await ids(repository, const ReviewFeedbackFilter(runId: 'r1')), ['f5', 'f4']);
      expect(await ids(repository, const ReviewFeedbackFilter(stepId: 'plan-approval')), ['f5']);
      expect(await ids(repository, const ReviewFeedbackFilter(resolution: ReviewFeedbackResolution.accept)), [
        'f4',
        'f2',
      ]);
      expect(await ids(repository, const ReviewFeedbackFilter(resolverKind: ReviewResolverKind.system)), ['f4']);
      expect(await ids(repository, ReviewFeedbackFilter(since: day2, until: day2)), ['f3', 'f2']);
      expect(await ids(repository, ReviewFeedbackFilter(since: day2)), ['f5', 'f4', 'f3', 'f2']);
      expect(await ids(repository, ReviewFeedbackFilter(until: day1)), ['f1']);
      expect(
        await ids(repository, const ReviewFeedbackFilter(projectId: 'p2', resolution: ReviewFeedbackResolution.accept)),
        isEmpty,
      );
    });

    test('limit and offset page the newest-first order', () async {
      final repository = await seeded();

      expect((await repository.list(const ReviewFeedbackFilter(), limit: 2, offset: 1)).map((row) => row.id), [
        'f4',
        'f3',
      ]);
      expect(await repository.list(const ReviewFeedbackFilter(), limit: 2, offset: 5), isEmpty);
    });
  });
}

Task _task({String id = 'task-1', String? agentExecutionId, Map<String, dynamic> configJson = const {'tokens': 100}}) =>
    Task(
      id: id,
      title: 'Portable task',
      description: 'Round-trip through the selected backend',
      status: TaskStatus.queued,
      acceptanceCriteria: 'Stored and loaded',
      configJson: configJson,
      createdAt: _instant,
      createdBy: 'contract',
      agentExecutionId: agentExecutionId,
      projectId: 'project-1',
    );
