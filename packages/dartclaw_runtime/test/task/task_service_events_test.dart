import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/src/task/task_event_recorder.dart';
import 'package:dartclaw_runtime/src/task/task_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:test/test.dart';

void main() {
  late InMemoryTaskRepository repo;
  late TestEventBus eventBus;
  late TaskService service;

  setUp(() {
    repo = InMemoryTaskRepository();
    eventBus = TestEventBus();
    service = TaskService(repo, eventBus: eventBus);
  });

  tearDown(() async {
    await eventBus.dispose();
    await service.dispose();
  });

  Task makeTask({String id = 'task-1', TaskStatus status = TaskStatus.draft}) {
    return Task(
      id: id,
      title: 'Test task',
      description: 'Do the work',
      status: status,
      configJson: const {},
      createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
    );
  }

  group('create()', () {
    test('autoStart:false does not fire any events', () async {
      await service.create(id: 'task-1', title: 'Draft', description: 'desc', autoStart: false);

      expect(eventBus.firedEvents, isEmpty);
    });

    test('autoStart:true fires TaskStatusChangedEvent for draft->queued', () async {
      final now = DateTime.parse('2026-03-10T10:00:00Z');

      await service.create(
        id: 'task-1',
        title: 'Auto start',
        description: 'desc',
        configJson: const {'needsWorktree': false},
        autoStart: true,
        now: now,
        trigger: 'user',
      );

      final events = eventBus.eventsOfType<TaskStatusChangedEvent>();
      expect(events, hasLength(1));
      expect(events.single.taskId, 'task-1');
      expect(events.single.oldStatus, TaskStatus.draft);
      expect(events.single.newStatus, TaskStatus.queued);
      expect(events.single.trigger, 'user');
      expect(events.single.timestamp, now);
    });

    test('autoStart:true uses default trigger "system"', () async {
      await service.create(
        id: 'task-1',
        title: 'Auto start',
        description: 'desc',
        configJson: const {'needsWorktree': false},
        autoStart: true,
      );

      final events = eventBus.eventsOfType<TaskStatusChangedEvent>();
      expect(events.single.trigger, 'system');
    });
  });

  group('transition()', () {
    test('fires TaskStatusChangedEvent with correct fields', () async {
      await repo.insert(makeTask(status: TaskStatus.queued));
      final now = DateTime.parse('2026-03-10T10:05:00Z');

      await service.transition('task-1', TaskStatus.running, now: now, trigger: 'executor');

      final events = eventBus.eventsOfType<TaskStatusChangedEvent>();
      expect(events, hasLength(1));
      expect(events.single.taskId, 'task-1');
      expect(events.single.oldStatus, TaskStatus.queued);
      expect(events.single.newStatus, TaskStatus.running);
      expect(events.single.trigger, 'executor');
      expect(events.single.timestamp, now);
    });

    test('fires event with default trigger "system"', () async {
      await repo.insert(makeTask(status: TaskStatus.queued));

      await service.transition('task-1', TaskStatus.running);

      final events = eventBus.eventsOfType<TaskStatusChangedEvent>();
      expect(events.single.trigger, 'system');
    });

    test('transition to review fires both TaskStatusChangedEvent and TaskReviewReadyEvent', () async {
      await repo.insert(makeTask(status: TaskStatus.running));

      await service.transition('task-1', TaskStatus.review, trigger: 'system');
      // Pump the async artifact lookup in _fireReviewReadyEvent.
      await Future<void>.delayed(Duration.zero);

      final statusEvents = eventBus.eventsOfType<TaskStatusChangedEvent>();
      final reviewEvents = eventBus.eventsOfType<TaskReviewReadyEvent>();
      expect(statusEvents, hasLength(1));
      expect(statusEvents.single.newStatus, TaskStatus.review);
      expect(reviewEvents, hasLength(1));
      expect(reviewEvents.single.taskId, 'task-1');
      expect(reviewEvents.single.artifactCount, 0);
      expect(reviewEvents.single.artifactKinds, isEmpty);
    });

    test('TaskReviewReadyEvent includes artifact count and kinds', () async {
      await repo.insert(makeTask(status: TaskStatus.running));
      await repo.insertArtifact(
        TaskArtifact(
          id: 'art-1',
          taskId: 'task-1',
          name: 'patch.diff',
          kind: ArtifactKind.diff,
          path: '/tmp/patch.diff',
          createdAt: DateTime.parse('2026-03-10T10:05:00Z'),
        ),
      );
      await repo.insertArtifact(
        TaskArtifact(
          id: 'art-2',
          taskId: 'task-1',
          name: 'notes.md',
          kind: ArtifactKind.document,
          path: '/tmp/notes.md',
          createdAt: DateTime.parse('2026-03-10T10:05:00Z'),
        ),
      );

      await service.transition('task-1', TaskStatus.review);
      await Future<void>.delayed(Duration.zero);

      final reviewEvents = eventBus.eventsOfType<TaskReviewReadyEvent>();
      expect(reviewEvents.single.artifactCount, 2);
      expect(reviewEvents.single.artifactKinds, containsAll(['diff', 'document']));
    });

    test('non-review transitions do not fire TaskReviewReadyEvent', () async {
      await repo.insert(makeTask(status: TaskStatus.queued));

      await service.transition('task-1', TaskStatus.running);
      await Future<void>.delayed(Duration.zero);

      expect(eventBus.eventsOfType<TaskReviewReadyEvent>(), isEmpty);
    });

    test('failed transition (state error) does not fire any events', () async {
      await repo.insert(makeTask(status: TaskStatus.draft));

      // draft -> running is invalid
      await expectLater(service.transition('task-1', TaskStatus.running), throwsA(isA<StateError>()));

      expect(eventBus.firedEvents, isEmpty);
    });
  });

  group('no EventBus', () {
    test('transition without EventBus does not throw', () async {
      final serviceNoEvents = TaskService(repo);
      addTearDown(serviceNoEvents.dispose);
      await repo.insert(makeTask(status: TaskStatus.queued));

      final result = await serviceNoEvents.transition('task-1', TaskStatus.running);

      expect(result.status, TaskStatus.running);
      expect(eventBus.firedEvents, isEmpty);
    });
  });

  group('TaskEventRecorder integration', () {
    late InMemoryTaskEventService eventService;
    late TaskEventRecorder recorder;

    setUp(() async {
      eventService = InMemoryTaskEventService();
      recorder = TaskEventRecorder(eventService: eventService);
    });

    tearDown(() async {
      await eventService.close();
    });

    test('a recorder without a transaction boundary is refused', () {
      expect(() => TaskService(repo, eventRecorder: recorder), throwsArgumentError);
    });

    test('transition() records statusChanged event via eventRecorder', () async {
      final serviceWithRecorder = TaskService(
        repo,
        eventBus: eventBus,
        eventRecorder: recorder,
        executionTransactor: const InMemoryExecutionRepositoryTransactor(),
      );
      addTearDown(serviceWithRecorder.dispose);

      await repo.insert(makeTask(status: TaskStatus.queued));
      await serviceWithRecorder.transition('task-1', TaskStatus.running, trigger: 'system');

      final events = await eventService.listForTask('task-1');
      expect(events, hasLength(1));
      expect(events[0].kind.name, 'statusChanged');
      expect(events[0].details['oldStatus'], 'queued');
      expect(events[0].details['newStatus'], 'running');
      expect(events[0].details['trigger'], 'system');
    });

    Future<TaskService> withFailedRecorder({Task? seed}) async {
      final directory = await Directory.systemTemp.createTemp('task-events-');
      addTearDown(() => directory.delete(recursive: true));
      final store = await FileExecutionStore.open('${directory.path}/execution.json');
      addTearDown(store.close);
      await eventService.close();
      final repository = FileTaskRepository(store);
      if (seed != null) await repository.insert(seed);
      return TaskService(
        repository,
        agentExecutionRepository: FileAgentExecutionRepository(store, eventBus: eventBus),
        executionTransactor: store,
        eventBus: eventBus,
        eventRecorder: recorder,
      );
    }

    test('transition publishes no status event when durable event recording fails', () async {
      final serviceWithRecorder = await withFailedRecorder(seed: makeTask(status: TaskStatus.queued));

      await expectLater(
        serviceWithRecorder.transition('task-1', TaskStatus.running, trigger: 'system'),
        throwsA(isA<StateError>()),
      );

      expect((await serviceWithRecorder.get('task-1'))?.status, TaskStatus.queued);
      expect(eventBus.eventsOfType<TaskStatusChangedEvent>(), isEmpty);
    });

    test('auto-start creation publishes no status event when durable event recording fails', () async {
      final serviceWithRecorder = await withFailedRecorder();

      await expectLater(
        serviceWithRecorder.create(
          id: 'task-2',
          title: 'Auto start',
          description: 'desc',
          configJson: const {'needsWorktree': false},
          autoStart: true,
          trigger: 'user',
        ),
        throwsA(isA<StateError>()),
      );

      expect(await serviceWithRecorder.get('task-2'), isNull);
      expect(eventBus.eventsOfType<TaskStatusChangedEvent>(), isEmpty);
    });

    test('create(autoStart: true) records statusChanged event via eventRecorder', () async {
      final serviceWithRecorder = TaskService(
        repo,
        eventBus: eventBus,
        eventRecorder: recorder,
        executionTransactor: const InMemoryExecutionRepositoryTransactor(),
      );
      addTearDown(serviceWithRecorder.dispose);

      await serviceWithRecorder.create(
        id: 'task-2',
        title: 'Auto start',
        description: 'desc',
        configJson: const {'needsWorktree': false},
        autoStart: true,
        trigger: 'user',
      );

      final events = await eventService.listForTask('task-2');
      expect(events, hasLength(1));
      expect(events[0].kind.name, 'statusChanged');
      expect(events[0].details['oldStatus'], 'draft');
      expect(events[0].details['trigger'], 'user');
    });

    test('null eventRecorder does not affect existing behavior', () async {
      final serviceNoRecorder = TaskService(repo, eventBus: eventBus);
      addTearDown(serviceNoRecorder.dispose);

      await repo.insert(makeTask(status: TaskStatus.queued));
      final result = await serviceNoRecorder.transition('task-1', TaskStatus.running);
      expect(result.status, TaskStatus.running);
    });
  });
}
