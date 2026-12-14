import 'dart:async';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/src/task/task_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun;
import 'package:dartclaw_workflow/testing.dart' show InMemoryWorkflowRunRepository;
import 'package:test/test.dart';

void main() {
  late InMemoryTaskRepository repo;
  late InMemoryAgentExecutionRepository agentExecutions;
  late TaskService service;

  setUp(() {
    repo = InMemoryTaskRepository();
    agentExecutions = InMemoryAgentExecutionRepository();
    service = TaskService(repo, agentExecutionRepository: agentExecutions);
  });

  group('create', () {
    test('stores the origin it is given, and only that origin', () async {
      const slack = RunOrigin(
        surface: 'slack',
        channelType: 'slack',
        recipientId: 'C0ENG',
        threadId: 'T1',
        sessionKey: 'agent:main:group:slack:C0ENG',
        senderId: 'U07',
      );
      await service.create(id: 'slack', title: 'Slack', description: 'From Slack', origin: slack);
      expect((await service.get('slack'))!.origin, slack);

      await service.create(
        id: 'forged',
        title: 'Forged',
        description: 'A caller-supplied origin',
        configJson: const {
          'origin': {
            'surface': 'slack',
            'channelType': 'slack',
            'recipientId': 'C0FORGE',
            'sessionKey': 'agent:main:group:slack:C0FORGE',
          },
        },
      );
      expect((await service.get('forged'))!.configJson.containsKey('origin'), isFalse);
      expect((await service.get('forged'))!.origin, RunOrigin.unknown);

      await service.create(id: 'plain', title: 'Plain', description: 'No origin');
      expect((await service.get('plain'))!.configJson.containsKey('origin'), isFalse);
    });

    test('creates task in draft status', () async {
      final task = await service.create(
        id: 'task-1',
        title: 'Draft task',
        description: 'Describe the work',
        now: DateTime.parse('2026-03-10T10:00:00Z'),
      );

      expect(task.status, TaskStatus.draft);
      expect((await repo.getById(task.id))?.status, TaskStatus.draft);
    });

    test('creates task with autoStart as queued', () async {
      final task = await service.create(
        id: 'task-1',
        title: 'Queued task',
        description: 'Describe the work',
        autoStart: true,
        configJson: const {'needsWorktree': true},
        now: DateTime.parse('2026-03-10T10:00:00Z'),
      );

      expect(task.status, TaskStatus.queued);
      expect(task.createdAt, DateTime.parse('2026-03-10T10:00:00Z'));
      expect(task.configJson['needsWorktree'], isTrue);
    });

    test('creates with all fields', () async {
      final task = await service.create(
        id: 'task-1',
        title: 'Task',
        description: 'Describe the work',
        goalId: 'goal-1',
        acceptanceCriteria: 'Done',
        configJson: const {'model': 'sonnet'},
        now: DateTime.parse('2026-03-10T10:00:00Z'),
      );

      expect(task.goalId, 'goal-1');
      expect(task.acceptanceCriteria, 'Done');
      expect(task.configJson, isEmpty);
      expect(task.model, 'sonnet');
    });

    test('creates with empty configJson by default', () async {
      final task = await service.create(id: 'task-1', title: 'Task', description: 'Describe the work');

      expect(task.configJson, isEmpty);
    });

    test('normalizes provider overrides to the canonical ID', () async {
      final task = await service.create(
        id: 'task-provider',
        title: 'Task',
        description: 'Describe the work',
        provider: ' CoDeX ',
      );

      expect(task.agentExecution?.provider, 'codex');
    });

    test('rejects blank provider overrides instead of inheriting the default', () async {
      await expectLater(
        () => service.create(id: 'task-provider', title: 'Task', description: 'Describe the work', provider: ' '),
        throwsArgumentError,
      );
    });

    test('reuses an existing agent execution without overwriting its richer fields', () async {
      await agentExecutions.create(
        AgentExecution(
          id: 'ae-existing',
          sessionId: 'sess-1',
          provider: 'codex',
          model: 'gpt-5.4',
          workspaceDir: '/tmp/workspace',
          budgetTokens: 50000,
        ),
      );

      final task = await service.create(
        id: 'task-1',
        title: 'Task',
        description: 'Describe the work',
        agentExecutionId: 'ae-existing',
        provider: 'claude',
        configJson: const {'model': 'should-not-win'},
        maxTokens: 1000,
      );

      expect(task.agentExecutionId, 'ae-existing');
      expect(task.agentExecution?.sessionId, 'sess-1');
      expect(task.agentExecution?.provider, 'codex');
      expect(task.agentExecution?.model, 'gpt-5.4');
      expect(task.agentExecution?.workspaceDir, '/tmp/workspace');
      expect(task.agentExecution?.budgetTokens, 50000);
    });

    test('persists an explicit security profile outside caller configJson', () async {
      final task = await service.create(
        id: 'task-profile',
        title: 'Task',
        description: 'Describe the work',
        securityProfile: 'restricted',
      );

      expect(task.configJson, {'securityProfile': 'restricted'});
    });

    test('creates a task without a category', () async {
      final task = await service.create(id: 'task', title: 'Task', description: 'Describe the work');

      expect(await repo.getById(task.id), isNotNull);
    });

    test('accepts an explicit false worktree declaration', () async {
      final task = await service.create(
        id: 'declared-task',
        title: 'Task',
        description: 'Describe the work',
        configJson: const {'needsWorktree': false},
      );

      expect(task.configJson['needsWorktree'], isFalse);
    });

    test('refuses securityProfile through configJson', () async {
      await expectLater(
        () => service.create(
          id: 'task-profile',
          title: 'Task',
          description: 'Describe the work',
          configJson: const {'securityProfile': 'restricted'},
        ),
        throwsArgumentError,
      );
    });

    test('refuses an unknown explicit security profile', () async {
      await expectLater(
        () => service.create(
          id: 'task-profile',
          title: 'Task',
          description: 'Describe the work',
          securityProfile: 'privileged',
        ),
        throwsArgumentError,
      );
    });
  });

  group('transition', () {
    test('without a feedback store, a transition handed a row commits as before and records nothing', () async {
      final transactor = _CountingTransactor();
      final standalone = TaskService(repo, executionTransactor: transactor);
      await repo.insert(_task(status: TaskStatus.review));

      final updated = await standalone.transition(
        'task-1',
        TaskStatus.accepted,
        trigger: 'user',
        feedback: ReviewFeedback(
          id: 'feedback-1',
          taskId: 'task-1',
          resolution: ReviewFeedbackResolution.accept,
          resolver: const ReviewResolver(kind: ReviewResolverKind.admin, surface: 'web'),
          createdAt: DateTime.parse('2026-03-10T10:15:00Z'),
        ),
      );

      expect(updated.status, TaskStatus.accepted);
      expect((await repo.getById('task-1'))!.status, TaskStatus.accepted);
      expect(transactor.transactions, 0);
    });

    test('a feedback store without an execution transactor is refused', () {
      expect(() => TaskService(repo, reviewFeedback: ReviewFeedbackRepository(_UnusedBackend())), throwsArgumentError);
    });

    test('transitions draft to queued', () async {
      await repo.insert(_task());

      final updated = await service.transition('task-1', TaskStatus.queued);

      expect(updated.status, TaskStatus.queued);
    });

    test('transitions queued to running sets startedAt', () async {
      await repo.insert(_task(status: TaskStatus.queued));
      final now = DateTime.parse('2026-03-10T10:05:00Z');

      final updated = await service.transition('task-1', TaskStatus.running, now: now);

      expect(updated.startedAt, now);
      expect(updated.completedAt, isNull);
    });

    test('transitions running to review without setting completedAt', () async {
      await repo.insert(_task(status: TaskStatus.running, startedAt: DateTime.parse('2026-03-10T10:05:00Z')));

      final updated = await service.transition(
        'task-1',
        TaskStatus.review,
        now: DateTime.parse('2026-03-10T10:10:00Z'),
      );

      expect(updated.status, TaskStatus.review);
      expect(updated.completedAt, isNull);
    });

    test('transitions review to accepted sets completedAt', () async {
      final now = DateTime.parse('2026-03-10T10:10:00Z');
      await repo.insert(_task(status: TaskStatus.review, startedAt: DateTime.parse('2026-03-10T10:05:00Z')));

      final updated = await service.transition('task-1', TaskStatus.accepted, now: now);

      expect(updated.completedAt, now);
    });

    test('transitions review to queued and persists transition-managed config fields', () async {
      await repo.insert(
        _task(
          status: TaskStatus.review,
          sessionId: 'session-1',
          configJson: const {'pushBackCount': 1, 'budget': 1000},
          startedAt: DateTime.parse('2026-03-10T10:05:00Z'),
          completedAt: DateTime.parse('2026-03-10T10:09:00Z'),
        ),
      );

      final updated = await service.transition('task-1', TaskStatus.queued);
      final persisted = await repo.getById('task-1');

      expect(updated.configJson, {'pushBackCount': 2, 'budget': 1000});
      expect(updated.sessionId, 'session-1');
      expect(updated.completedAt, isNull);
      expect(persisted?.configJson, {'pushBackCount': 2, 'budget': 1000});
      expect(persisted?.sessionId, 'session-1');
      expect(persisted?.completedAt, isNull);
    });

    test('transitions can persist config overrides atomically with the status update', () async {
      await repo.insert(
        _task(
          status: TaskStatus.running,
          configJson: const {'origin': 'channel'},
          startedAt: DateTime.parse('2026-03-10T10:05:00Z'),
        ),
      );

      final updated = await service.transition(
        'task-1',
        TaskStatus.failed,
        configJson: const {'origin': 'channel', 'errorSummary': 'Turn execution failed'},
      );

      expect(updated.status, TaskStatus.failed);
      expect(updated.configJson, {'origin': 'channel', 'errorSummary': 'Turn execution failed'});
      expect((await repo.getById('task-1'))!.configJson, {
        'origin': 'channel',
        'errorSummary': 'Turn execution failed',
      });
    });

    test('invalid transition throws StateError', () async {
      await repo.insert(_task());

      expect(() => service.transition('task-1', TaskStatus.running), throwsA(isA<StateError>()));
    });

    test('transition on missing task throws ArgumentError', () {
      expect(() => service.transition('missing', TaskStatus.queued), throwsA(isA<ArgumentError>()));
    });

    test('uses provided timestamp', () async {
      final now = DateTime.parse('2026-03-10T10:05:00Z');
      await repo.insert(_task(status: TaskStatus.queued));

      final updated = await service.transition('task-1', TaskStatus.running, now: now);

      expect(updated.startedAt, now);
    });

    test('returns the committed transition snapshot without rereading', () async {
      final now = DateTime.parse('2026-03-10T10:05:00Z');
      await repo.insert(_task(status: TaskStatus.queued));
      repo.taskReturnedOnNextReadAfterSuccessfulTransition = _task(
        status: TaskStatus.review,
        startedAt: DateTime.parse('2026-03-10T10:04:00Z'),
      );

      final updated = await service.transition('task-1', TaskStatus.running, now: now);

      expect(updated.status, TaskStatus.running);
      expect(updated.startedAt, now);
    });

    test('throws when task status changed before atomic write', () async {
      await repo.insert(_task(status: TaskStatus.queued));
      repo.concurrentStatusOnNextTransition = TaskStatus.review;

      expect(() => service.transition('task-1', TaskStatus.running), throwsA(isA<StateError>()));
    });
  });

  group('updateFields', () {
    test('persists container placement on the agent execution', () async {
      final task = await service.create(id: 'placement', title: 'Task', description: 'Work', provider: 'codex');
      await service.updateFields(task.id, sessionId: 'placement-session');
      await service.updateFields(task.id, containerJson: '{"profile":"workspace"}');

      final execution = await agentExecutions.get(task.agentExecutionId!);
      expect(execution?.containerJson, '{"profile":"workspace"}');
      expect(execution?.sessionId, 'placement-session');
      expect(execution?.provider, 'codex');
      expect((await service.get(task.id))?.agentExecution?.containerJson, '{"profile":"workspace"}');

      await service.updateFields(task.id, title: 'Updated');
      expect((await service.get(task.id))?.agentExecution?.containerJson, '{"profile":"workspace"}');
      await service.updateFields(task.id, containerJson: null);
      expect((await agentExecutions.get(task.agentExecutionId!))?.containerJson, isNull);
    });

    test('updates title', () async {
      await repo.insert(_task());

      final updated = await service.updateFields('task-1', title: 'Updated');

      expect(updated.title, 'Updated');
      expect(updated.description, 'Describe the work');
    });

    test('updates multiple fields', () async {
      await repo.insert(_task());

      final updated = await service.updateFields(
        'task-1',
        title: 'Updated',
        description: 'New description',
        acceptanceCriteria: 'Tests pass',
        configJson: const {'model': 'opus'},
      );

      expect(updated.title, 'Updated');
      expect(updated.description, 'New description');
      expect(updated.acceptanceCriteria, 'Tests pass');
      expect(updated.configJson, {'model': 'opus'});
    });

    test('throws on terminal task', () async {
      await repo.insert(_task(status: TaskStatus.accepted));

      expect(() => service.updateFields('task-1', title: 'Updated'), throwsA(isA<StateError>()));
    });

    test('throws on missing task', () {
      expect(() => service.updateFields('missing', title: 'Updated'), throwsA(isA<ArgumentError>()));
    });

    test('updates sessionId', () async {
      await repo.insert(_task(configJson: const {'model': 'sonnet'}));

      final updated = await service.updateFields('task-1', sessionId: 'session-9');

      expect(updated.sessionId, 'session-9');
      expect(updated.configJson, {'model': 'sonnet'});
    });

    test('updates worktreeJson', () async {
      await repo.insert(_task());

      final updated = await service.updateFields('task-1', worktreeJson: const {'branch': 'task-1'});

      expect(updated.worktreeJson, {'branch': 'task-1'});
    });

    test('throws when status changes before mutable update is written', () async {
      await repo.insert(_task());
      repo.concurrentStatusOnNextMutableUpdate = TaskStatus.running;

      await expectLater(
        service.updateFields('task-1', title: 'Updated'),
        throwsA(
          isA<StateError>().having((error) => error.message, 'message', contains('expected draft, found running')),
        ),
      );

      final current = await repo.getById('task-1');
      expect(current?.title, 'Task title');
      expect(current?.status, TaskStatus.running);
    });
  });

  group('delete', () {
    test('preserves a terminal workflow task when the parent could still resume', () async {
      await repo.insert(_task(status: TaskStatus.accepted).copyWith(workflowRunId: 'workflow-run'));

      await expectLater(service.delete('task-1'), throwsStateError);

      expect(await repo.getById('task-1'), isNotNull);
    });

    test('allows deleting a terminal workflow task after the parent finishes', () async {
      final runs = InMemoryWorkflowRunRepository();
      final now = DateTime.now();
      await runs.insert(
        WorkflowRun(
          id: 'workflow-run',
          definitionName: 'workflow',
          status: WorkflowRunStatus.completed,
          startedAt: now,
          updatedAt: now,
        ),
      );
      final service = TaskService(repo, workflowRuns: runs);
      await repo.insert(_task(status: TaskStatus.accepted).copyWith(workflowRunId: 'workflow-run'));

      await service.delete('task-1');

      expect(await repo.getById('task-1'), isNull);
    });

    test('deletes terminal task', () async {
      await repo.insert(_task(status: TaskStatus.accepted));

      await service.delete('task-1');

      expect(await repo.getById('task-1'), isNull);
    });

    test('throws on non-terminal task', () async {
      await repo.insert(_task());

      expect(() => service.delete('task-1'), throwsA(isA<StateError>()));
    });

    test('throws on missing task', () {
      expect(() => service.delete('missing'), throwsA(isA<ArgumentError>()));
    });
  });

  group('artifacts', () {
    test('adds artifact', () async {
      final now = DateTime.parse('2026-03-10T10:00:00Z');
      await repo.insert(_task());

      final artifact = await service.addArtifact(
        id: 'artifact-1',
        taskId: 'task-1',
        name: 'Patch',
        kind: ArtifactKind.diff,
        path: '/tmp/patch.diff',
        now: now,
      );

      expect(artifact.createdAt, now);
      expect(await service.getArtifact('artifact-1'), isNotNull);
    });

    test('lists artifacts by task', () async {
      await repo.insert(_task());
      await service.addArtifact(
        id: 'artifact-1',
        taskId: 'task-1',
        name: 'Patch',
        kind: ArtifactKind.diff,
        path: '/tmp/patch.diff',
      );
      await service.addArtifact(
        id: 'artifact-2',
        taskId: 'task-1',
        name: 'Doc',
        kind: ArtifactKind.document,
        path: '/tmp/doc.md',
      );

      final artifacts = await service.listArtifacts('task-1');

      expect(artifacts, hasLength(2));
    });

    test('gets artifact by id', () async {
      await repo.insert(_task());
      await service.addArtifact(
        id: 'artifact-1',
        taskId: 'task-1',
        name: 'Patch',
        kind: ArtifactKind.diff,
        path: '/tmp/patch.diff',
      );

      final artifact = await service.getArtifact('artifact-1');

      expect(artifact?.name, 'Patch');
    });

    test('deletes artifact', () async {
      await repo.insert(_task());
      await service.addArtifact(
        id: 'artifact-1',
        taskId: 'task-1',
        name: 'Patch',
        kind: ArtifactKind.diff,
        path: '/tmp/patch.diff',
      );

      await service.deleteArtifact('artifact-1');

      expect(await service.getArtifact('artifact-1'), isNull);
    });

    test('throws when parent task is missing', () {
      expect(
        () => service.addArtifact(
          id: 'artifact-1',
          taskId: 'missing',
          name: 'Patch',
          kind: ArtifactKind.diff,
          path: '/tmp/patch.diff',
        ),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('mergeConfigJson', () {
    test('returns the task unchanged when status is terminal (no throw)', () async {
      final created = await service.create(
        id: 'task-merge-terminal',
        title: 'Will be cancelled',
        description: 'desc',
        autoStart: true,
      );
      await service.transition(created.id, TaskStatus.cancelled);

      final result = await service.mergeConfigJson(created.id, const {'token_breakdown': 1});

      expect(result.status.terminal, isTrue);
      final stored = await repo.getById(created.id);
      expect(stored?.configJson.containsKey('token_breakdown'), isFalse);
    });
  });

  group('dispose', () {
    test('disposes repository', () async {
      await service.dispose();

      expect(repo.disposed, isTrue);
    });
  });
}

Task _task({
  String id = 'task-1',
  TaskStatus status = TaskStatus.draft,
  String? goalId,
  String? acceptanceCriteria,
  String? sessionId,
  Map<String, dynamic> configJson = const {},
  Map<String, dynamic>? worktreeJson,
  DateTime? startedAt,
  DateTime? completedAt,
}) {
  return Task(
    id: id,
    title: 'Task title',
    description: 'Describe the work',
    status: status,
    goalId: goalId,
    acceptanceCriteria: acceptanceCriteria,
    sessionId: sessionId,
    configJson: configJson,
    worktreeJson: worktreeJson,
    createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
    startedAt: startedAt,
    completedAt: completedAt,
  );
}

final class _CountingTransactor implements ExecutionRepositoryTransactor {
  int transactions = 0;

  @override
  Future<T> transaction<T>(FutureOr<T> Function() action) async {
    transactions++;
    return action();
  }
}

final class _UnusedBackend implements DatabaseBackend {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}
