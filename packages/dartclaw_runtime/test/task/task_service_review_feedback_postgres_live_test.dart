@Tags(['integration'])
library;

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';

const _admin = ReviewResolver(kind: ReviewResolverKind.admin, surface: 'web');

void main() {
  group('task version and execution atomicity', () {
    test('a worktree edit paused across cancellation cannot reopen the execution', () async {
      await _withTaskStore((store) async {
        await store.tasks.create(id: 'task', title: 'work', description: 'do', autoStart: true);
        await store.tasks.transition('task', TaskStatus.running);
        final stale = (await store.tasks.get('task'))!;
        final editor = stale.copyWith(worktreeJson: {'path': '/checkout'});
        final other = await openPostgresTestConnection(store.backend.connectionPosture, namespace: store.namespace);
        try {
          await other.runTx((tx) async {
            await tx.execute(
              "UPDATE tasks SET status='cancelled', completed_at='2026-01-05T00:00:00Z', version=version+1 WHERE id='task'",
            );
            await tx.execute("UPDATE agent_executions SET completed_at='2026-01-05T00:00:00Z' WHERE id='ae-task'");
          });
        } finally {
          await other.close();
        }
        final before = await store.snapshot('task');
        expect(await store.repository.updateMutableFieldsIfStatus(editor, expectedStatus: stale.status), isFalse);
        expect(await store.snapshot('task'), before);
        await expectLater(store.repository.update(editor), throwsArgumentError);
        expect(await store.snapshot('task'), before);
      });
    });

    test('two edits from the same version commit one coherent task and execution', () async {
      await _withTaskStore((store) async {
        final original = await store.tasks.create(id: 'task', title: 'work', description: 'do');
        final winners = await Future.wait([
          for (final name in ['a', 'b'])
            store.repository.updateMutableFieldsIfStatus(
              original.copyWith(title: name, sessionId: name),
              expectedStatus: TaskStatus.draft,
            ),
        ]);
        expect(winners.where((won) => won), hasLength(1));
        final task = (await store.tasks.get('task'))!;
        expect(task.version, original.version + 1);
        expect(task.title, winners.first ? 'a' : 'b');
        expect(task.sessionId, task.title);
        await store.tasks.mergeConfigJson('task', {'new': true});
        expect(await store.repository.updateMutableFieldsIfStatus(task, expectedStatus: task.status), isFalse);
        expect((await store.tasks.get('task'))!.configJson, {'new': true});
      });
    });
  });

  test('a rejected status event rolls back checkout and auto-start without publishing', () async {
    await _withTaskStore((store) async {
      await store.tasks.create(id: 'task', title: 'work', description: 'do', autoStart: true);
      final before = await store.snapshot('task');
      final announced = <DartclawEvent>[];
      final listener = store.bus.on<DartclawEvent>().listen(announced.add);
      try {
        await store.backend.execute('ALTER TABLE task_events ADD CONSTRAINT fault CHECK (false) NOT VALID');
        await expectLater(store.tasks.transition('task', TaskStatus.running), throwsA(isA<StorageException>()));
        expect(await store.snapshot('task'), before);
        await expectLater(
          store.tasks.create(id: 'another', title: 'other', description: 'do', autoStart: true),
          throwsA(isA<StorageException>()),
        );
        expect(await store.tasks.get('another'), isNull);
        expect(await store.snapshot('task'), before);
        expect(announced, isEmpty);
      } finally {
        await listener.cancel();
      }
    });
  });

  group('task version and execution atomicity', () {
    test('a rejected execution edit rolls back the task and version', () async {
      await _withTaskStore((store) async {
        final task = await store.tasks.create(id: 'task', title: 'work', description: 'do');
        final before = await store.snapshot(task.id);
        await store.backend.execute('ALTER TABLE agent_executions ADD CONSTRAINT fault CHECK (session_id IS NULL)');
        await expectLater(
          store.repository.updateMutableFieldsIfStatus(
            task.copyWith(title: 'forbidden', sessionId: 'refused'),
            expectedStatus: task.status,
          ),
          throwsA(isA<StorageException>()),
        );
        expect(await store.snapshot(task.id), before);
      });
    });
  });

  group('task review feedback atomicity', () {
    test('a rejected push-back event rolls back feedback and earlier status notifications', () async {
      await _withTaskStore((store) async {
        final ready = store.bus.on<TaskReviewReadyEvent>().first;
        await store.inReview('task');
        await ready;
        final before = await store.snapshot('task');
        await store.backend.execute("ALTER TABLE task_events ADD CONSTRAINT fault CHECK (kind <> 'pushBack')");
        final announced = <DartclawEvent>[];
        final listener = store.bus.on<DartclawEvent>().listen(announced.add);
        try {
          await expectLater(
            store.tasks.transition(
              'task',
              TaskStatus.running,
              feedback: _row('task', ReviewFeedbackResolution.pushBack, 'revise'),
            ),
            throwsA(isA<StorageException>()),
          );
          expect(await store.snapshot('task'), before);
          expect(await store.feedback.list(const ReviewFeedbackFilter()), isEmpty);
          expect(announced, isEmpty);
        } finally {
          await listener.cancel();
        }
      });
    });

    test('a push-back and its feedback row commit together', () async {
      await _withTaskStore((store) async {
        await store.inReview('task-1');

        await store.tasks.transition(
          'task-1',
          TaskStatus.running,
          configJson: {'pushBackComment': 'Read the skills first'},
          trigger: 'user',
          feedback: _row('task-1', ReviewFeedbackResolution.pushBack, 'Read the skills first'),
        );

        final task = (await store.tasks.get('task-1'))!;
        expect(task.status, TaskStatus.running);
        expect(task.configJson['pushBackComment'], 'Read the skills first');
        final rows = await store.feedback.list(const ReviewFeedbackFilter(taskId: 'task-1'));
        expect(rows.map((row) => (row.resolution, row.text)), [
          (ReviewFeedbackResolution.pushBack, 'Read the skills first'),
        ]);
      });
    });

    test('an unwritable row commits nothing: task, config and events stay as they were', () async {
      await _withTaskStore((store) async {
        await store.inReview('task-1');
        final before = await store.snapshot('task-1');
        await store.backend.execute('ALTER TABLE review_feedback RENAME TO review_feedback_away');
        try {
          for (final (status, config, resolution) in [
            (TaskStatus.accepted, null, ReviewFeedbackResolution.accept),
            (TaskStatus.running, {'pushBackComment': 'Add a test'}, ReviewFeedbackResolution.pushBack),
          ]) {
            await expectLater(
              store.tasks.transition(
                'task-1',
                status,
                configJson: config,
                trigger: 'user',
                feedback: _row('task-1', resolution, ''),
              ),
              throwsA(isA<StorageException>()),
            );
            expect(await store.snapshot('task-1'), before, reason: status.name);
          }
        } finally {
          await store.backend.execute('ALTER TABLE review_feedback_away RENAME TO review_feedback');
        }

        await store.tasks.transition(
          'task-1',
          TaskStatus.accepted,
          trigger: 'user',
          feedback: _row('task-1', ReviewFeedbackResolution.accept, ''),
        );

        expect((await store.tasks.get('task-1'))!.status, TaskStatus.accepted);
        expect(await store.feedback.list(const ReviewFeedbackFilter(taskId: 'task-1')), hasLength(1));
      });
    });

    test('a transition that loses a concurrent status change leaves no row', () async {
      await _withTaskStore((store) async {
        await store.inReview('task-1');
        store.repository.stale = await store.tasks.get('task-1');
        await store.backend.execute("UPDATE tasks SET status = 'rejected' WHERE id = 'task-1'");

        await expectLater(
          store.tasks.transition(
            'task-1',
            TaskStatus.accepted,
            trigger: 'user',
            feedback: _row('task-1', ReviewFeedbackResolution.accept, ''),
          ),
          throwsA(isA<StateError>()),
        );

        expect(await store.feedback.list(const ReviewFeedbackFilter()), isEmpty);
        expect((await store.tasks.get('task-1'))!.status, TaskStatus.rejected);
      });
    });

    test('review owner settles a revision and a verdict on the committed version', () async {
      await _withTaskStore((store) async {
        await store.inReview('actual');
        final service = TaskReviewService(tasks: store.tasks);
        final before = (await store.tasks.get('actual'))!;
        final done = store.bus.on<TaskStatusChangedEvent>().firstWhere((e) => e.newStatus == TaskStatus.running);
        expect(
          await service.review('actual', 'push_back', comment: 'request', trigger: 'user', resolver: _admin),
          isA<ReviewSuccess>(),
        );
        await done;
        final after = (await store.tasks.get('actual'))!;
        expect(after.version, before.version + 1);
        expect(after.configJson['pushBackCount'], 1);
        final history = await store.events.listForTask('actual');
        expect(history.map((e) => e.kind), containsAll([TaskEventKind.statusChanged, TaskEventKind.pushBack]));
        await store.tasks.transition('actual', TaskStatus.review);
        expect(await service.review('actual', 'reject', trigger: 'user', resolver: _admin), isA<ReviewSuccess>());
        final rows = await store.feedback.list(const ReviewFeedbackFilter(taskId: 'actual'));
        expect(
          rows.map((r) => (r.text, r.resolution, r.resolver.surface)),
          unorderedEquals([
            ('request', ReviewFeedbackResolution.pushBack, 'web'),
            ('', ReviewFeedbackResolution.reject, 'web'),
          ]),
        );
      });
    });
  });
  test('the row append adds under 20 ms p95 inside the transition transaction over 200 transitions', () async {
    await _withTaskStore((store) async {
      await store.inReview('task-1');
      for (var round = 0; round < 200; round++) {
        await store.tasks.transition(
          'task-1',
          TaskStatus.running,
          trigger: 'user',
          feedback: _row('task-1', ReviewFeedbackResolution.pushBack, 'Round $round'),
        );
        await store.tasks.transition('task-1', TaskStatus.review);
      }

      final appends = store.timing.durations;
      expect(appends, hasLength(200));
      final sorted = [...appends]..sort();
      final p95 = sorted[(sorted.length * 0.95).ceil() - 1];
      expect(p95, lessThan(const Duration(milliseconds: 20)), reason: 'p95 $p95');
      expect(await store.feedback.list(const ReviewFeedbackFilter(), limit: 500), hasLength(200));
    });
  });
}

var _rows = 0;

ReviewFeedback _row(String taskId, ReviewFeedbackResolution resolution, String text) => ReviewFeedback(
  id: 'feedback-${_rows++}',
  taskId: taskId,
  resolution: resolution,
  text: text,
  resolver: _admin,
  createdAt: DateTime.now(),
);

Future<void> _withTaskStore(Future<void> Function(_TaskStore store) body) =>
    withPostgresBackend((backend, namespace) async {
      final events = TaskEventService(backend);
      final bus = EventBus();
      addTearDown(bus.dispose);
      final timing = _TimingBackend(backend);
      final repository = _StaleReadTaskRepository(backend);
      final store = _TaskStore(
        backend: backend,
        namespace: namespace,
        bus: bus,
        repository: repository,
        timing: timing,
        events: events,
        feedback: ReviewFeedbackRepository(backend),
        tasks: TaskService(
          repository,
          eventBus: bus,
          agentExecutionRepository: DatabaseAgentExecutionRepository(backend),
          executionTransactor: DatabaseExecutionRepositoryTransactor(backend),
          eventRecorder: TaskEventRecorder(eventService: events, eventBus: bus),
          reviewFeedback: ReviewFeedbackRepository(timing),
        ),
      );
      await body(store);
    });

final class _TaskStore {
  new({
    required this.backend,
    required this.bus,
    required this.namespace,
    required this.repository,
    required this.timing,
    required this.events,
    required this.feedback,
    required this.tasks,
  });

  final PostgresBackend backend;
  final EventBus bus;
  final String namespace;
  final _StaleReadTaskRepository repository;
  final _TimingBackend timing;
  final TaskEventService events;
  final ReviewFeedbackRepository feedback;
  final TaskService tasks;

  Future<void> inReview(String id) async {
    await tasks.create(id: id, title: 'Add retry to sync', description: 'Retry failed syncs.', autoStart: true);
    await tasks.transition(id, TaskStatus.running);
    await tasks.transition(id, TaskStatus.review);
  }

  Future<Object?> snapshot(String id) async => [
    await backend.query('SELECT * FROM tasks WHERE id = ?', [id]),
    (await events.listForTask(id)).map((event) => event.toJson()).toList(),
    await backend.query('SELECT * FROM agent_executions'),
  ];
}

/// Serves one stale read of a task, as a writer that read before a concurrent status change does.
final class _StaleReadTaskRepository extends DatabaseTaskRepository {
  new(super.backend);

  Task? stale;

  @override
  Future<Task?> getById(String id) async {
    final task = stale;
    if (task != null && task.id == id) {
      stale = null;
      return task;
    }
    return super.getById(id);
  }
}

/// Times each execute; the feedback repository's only execute is its INSERT.
final class _TimingBackend implements DatabaseBackend {
  new(this._delegate);

  final DatabaseBackend _delegate;
  final durations = <Duration>[];

  @override
  Future<int> execute(String sql, [List<Object?> parameters = const []]) async {
    final watch = Stopwatch()..start();
    try {
      return await _delegate.execute(sql, parameters);
    } finally {
      durations.add(watch.elapsed);
    }
  }

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> parameters = const []]) =>
      _delegate.query(sql, parameters);

  @override
  Future<DatabaseStatement> prepare(String sql) => _delegate.prepare(sql);

  @override
  Future<T> transaction<T>(Future<T> Function(DatabaseBackend tx) body) => _delegate.transaction(body);

  @override
  Future<void> close() => _delegate.close();
}
