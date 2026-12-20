import 'package:dartclaw_runtime/src/task/task_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:test/test.dart';

void main() {
  group('InMemoryTaskRepository', () => _runLockingTests(() => InMemoryTaskRepository()));

  group('InMemoryTaskRepository with AgentExecution persistence', () {
    late InMemoryTaskRepository repo;
    late InMemoryAgentExecutionRepository agentExecutions;
    late TaskService service;

    setUp(() {
      repo = InMemoryTaskRepository();
      agentExecutions = InMemoryAgentExecutionRepository();
      service = TaskService(repo, agentExecutionRepository: agentExecutions);
    });

    tearDown(() async {
      await service.dispose();
    });

    test('failed optimistic-lock transition does not mutate agent execution timing', () async {
      final created = await service.create(
        id: 'task-1',
        title: 'Execution-backed task',
        description: 'desc',
        configJson: const {'needsWorktree': false},
        autoStart: true,
        provider: 'codex',
      );
      final baselineExecution = created.agentExecution!;

      repo.concurrentVersionOnNextTransition = true;

      await expectLater(service.transition('task-1', TaskStatus.running), throwsA(isA<VersionConflictException>()));

      final persistedExecution = await agentExecutions.get(baselineExecution.id);
      expect(persistedExecution?.startedAt, baselineExecution.startedAt);
      expect(persistedExecution?.completedAt, baselineExecution.completedAt);
    });
  });

  group('InMemoryTaskRepository with AgentExecution persistence and transaction boundary', () {
    late InMemoryTaskRepository repo;
    late InMemoryAgentExecutionRepository agentExecutions;
    late TaskService service;

    setUp(() {
      repo = InMemoryTaskRepository();
      agentExecutions = InMemoryAgentExecutionRepository();
      service = TaskService(
        repo,
        agentExecutionRepository: agentExecutions,
        executionTransactor: const InMemoryExecutionRepositoryTransactor(),
      );
    });

    tearDown(() async {
      await service.dispose();
    });

    test('failed optimistic-lock transition does not mutate agent execution timing', () async {
      final created = await service.create(
        id: 'task-1',
        title: 'Execution-backed task',
        description: 'desc',
        configJson: const {'needsWorktree': false},
        autoStart: true,
        provider: 'codex',
      );
      final baselineExecution = created.agentExecution!;

      repo.concurrentVersionOnNextTransition = true;

      await expectLater(service.transition('task-1', TaskStatus.running), throwsA(isA<VersionConflictException>()));

      final persistedExecution = await agentExecutions.get(baselineExecution.id);
      expect(persistedExecution?.startedAt, baselineExecution.startedAt);
      expect(persistedExecution?.completedAt, baselineExecution.completedAt);
    });

    test('failed mutable update does not mutate agent execution session id', () async {
      final created = await service.create(
        id: 'task-1',
        title: 'Execution-backed task',
        description: 'desc',
        configJson: const {'needsWorktree': false},
        autoStart: true,
        provider: 'codex',
      );
      final baselineExecution = created.agentExecution!;

      repo.concurrentStatusOnNextMutableUpdate = TaskStatus.running;

      await expectLater(service.updateFields('task-1', sessionId: 'session-2'), throwsA(isA<StateError>()));

      final persistedExecution = await agentExecutions.get(baselineExecution.id);
      expect(persistedExecution?.sessionId, baselineExecution.sessionId);
    });
  });

  group('Version model field', () {
    test('Task defaults version to 1', () {
      final task = Task(
        id: 'task-1',
        title: 'Test',
        description: 'desc',
        configJson: const {},
        createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
      );

      expect(task.version, 1);
    });

    test('Task.toJson includes version', () {
      final task = Task(
        id: 'task-1',
        title: 'Test',
        description: 'desc',
        configJson: const {},
        createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
      );

      expect(task.toJson()['version'], 1);
    });

    test('Task.fromJson reads version with fallback to 1', () {
      final json = {
        'id': 'task-1',
        'title': 'Test',
        'description': 'desc',
        'status': 'draft',
        'configJson': <String, dynamic>{},
        'createdAt': '2026-03-10T10:00:00.000Z',
      };

      final task = Task.fromJson(json);
      expect(task.version, 1);
    });

    test('Task.fromJson reads explicit version', () {
      final json = {
        'id': 'task-1',
        'title': 'Test',
        'description': 'desc',
        'status': 'draft',
        'version': 5,
        'configJson': <String, dynamic>{},
        'createdAt': '2026-03-10T10:00:00.000Z',
      };

      final task = Task.fromJson(json);
      expect(task.version, 5);
    });

    test('Task.copyWith updates version', () {
      final task = Task(
        id: 'task-1',
        title: 'Test',
        description: 'desc',
        configJson: const {},
        createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
      );

      final updated = task.copyWith(version: 3);
      expect(updated.version, 3);
    });

    test('VersionConflictException message includes task id and versions', () {
      final ex = VersionConflictException(taskId: 'task-1', expectedVersion: 2, currentVersion: 3);

      expect(ex.toString(), contains('task-1'));
      expect(ex.toString(), contains('2'));
      expect(ex.toString(), contains('3'));
    });
  });
}

void _runLockingTests(TaskRepository Function() repoFactory) {
  late TaskRepository repo;
  late TaskService service;

  setUp(() {
    repo = repoFactory();
    service = TaskService(repo);
  });

  tearDown(() async {
    await service.dispose();
  });

  Task makeTask({TaskStatus status = TaskStatus.draft}) {
    return Task(
      id: 'task-1',
      title: 'Test task',
      description: 'Do the work',
      status: status,
      configJson: const {},
      createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
    );
  }

  test('successful transition increments version', () async {
    await repo.insert(makeTask(status: TaskStatus.queued));

    final before = (await repo.getById('task-1'))!;
    expect(before.version, 1);

    await service.transition('task-1', TaskStatus.running);

    final after = (await repo.getById('task-1'))!;
    expect(after.version, 2);
  });

  test('multiple successive transitions each increment version', () async {
    await repo.insert(makeTask(status: TaskStatus.queued));

    await service.transition('task-1', TaskStatus.running);
    await service.transition('task-1', TaskStatus.review);

    final task = (await repo.getById('task-1'))!;
    expect(task.version, 3);
  });

  test('edits return the committed version and stale calls cannot act on newer work', () async {
    final queued = makeTask(status: TaskStatus.queued);
    await repo.insert(queued);
    final running = await service.transition(queued.id, TaskStatus.running);
    final edited = await service.updateFields(queued.id, title: 'edited');
    expect([running.version, edited.version], [2, 3]);
    expect(await repo.updateMutableFieldsIfStatus(running, expectedStatus: running.status), isFalse);
    await expectLater(
      service.transition(running.id, TaskStatus.review, expectedVersion: running.version),
      throwsA(isA<VersionConflictException>()),
    );
    expect((await service.get(queued.id))!.toJson(), edited.toJson());
  });

  test('version conflict: throws VersionConflictException when version is stale', () async {
    // Use InMemoryTaskRepository-specific helper only for this test variant
    if (repo is InMemoryTaskRepository) {
      await repo.insert(makeTask(status: TaskStatus.queued));
      final taskBefore = (await repo.getById('task-1'))!;

      // Simulate a concurrent write bumping the version.
      (repo as InMemoryTaskRepository).concurrentVersionOnNextTransition = true;

      await expectLater(
        service.transition('task-1', TaskStatus.running),
        throwsA(
          isA<VersionConflictException>()
              .having((e) => e.taskId, 'taskId', 'task-1')
              .having((e) => e.expectedVersion, 'expectedVersion', taskBefore.version),
        ),
      );
    }
  });

  test('newly created task has version 1', () async {
    final created = await service.create(id: 'task-1', title: 'New task', description: 'desc');

    expect(created.version, 1);
    final stored = (await repo.getById('task-1'))!;
    expect(stored.version, 1);
  });
}
