@Tags(['integration'])
library;

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show ImprovementSignalBatch, ImprovementSignalKind;
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';
import 'improvement_fixtures.dart';

void main() {
  Future<void> withFixtures(Future<void> Function(ImprovementFixtures f) body) =>
      withPostgresBackend((backend, _) async {
        await body(ImprovementFixtures(backend));
      });

  List<Object?> shape(ImprovementSignalBatch batch) => [
    for (final signal in batch.signals)
      (signal.kind, signal.runId, signal.taskId, signal.stepId, signal.resolution, signal.text),
  ];

  test("the project's five trusted signals in the window, oldest first, mapped to runs", () async {
    await withFixtures((f) async {
      await seedProjectSignals(f);
      final until = afterStart(60);

      final batch = await f.reader().read(projectId: 'acme', after: windowStart, until: until);

      expect(shape(batch), [
        (ImprovementSignalKind.feedback, 'task-a', 'task-a', null, 'push_back', 'Read the skills first'),
        (ImprovementSignalKind.feedback, 'run-w', null, 'plan-approval', 'changes_requested', 'Split the migration'),
        (ImprovementSignalKind.runFailed, 'run-f', null, null, null, null),
        (ImprovementSignalKind.taskError, 'run-w', 'task-c', 'implement', null, null),
        (ImprovementSignalKind.taskRetry, 'task-b', 'task-b', null, null, null),
      ]);
      expect(batch.signals.map((signal) => signal.at), [
        afterStart(1),
        afterStart(2),
        afterStart(10),
        afterStart(11),
        afterStart(12).add(const Duration(seconds: 1)),
      ]);
      expect(batch.signals.map((signal) => signal.at.isUtc), everyElement(isTrue));
      expect(batch.truncated, isFalse);
    });
  });

  test('no error text, no other resolver kind, no other project and nothing at or before after', () async {
    await withFixtures((f) async {
      await seedProjectSignals(f);
      final batch = await f.reader().read(projectId: 'acme', after: windowStart, until: afterStart(60));

      final rendered = [
        for (final signal in batch.signals)
          [signal.runId, signal.text, signal.failureKind, signal.resolution].join('|'),
      ].join('\n');
      for (final text in leakedText) {
        expect(rendered, isNot(contains(text)), reason: text);
      }
      expect(batch.signals.where((signal) => signal.kind == ImprovementSignalKind.feedback), hasLength(2));
      for (final signal in batch.signals.where((signal) => signal.kind != ImprovementSignalKind.feedback)) {
        expect(signal.text, isNull, reason: signal.kind.wireName);
      }

      // A signal exactly at `after` is outside; one exactly at `until` is inside.
      final edges = await f.reader().read(projectId: 'acme', after: afterStart(1), until: afterStart(10));
      expect(edges.signals.map((signal) => signal.at), [afterStart(2), afterStart(10)]);
    });
  });

  test('a failed workflow step carries its recorded failure kind; deleted tasks and invalid details neither throw '
      'nor leak', () async {
    await withFixtures((f) async {
      await f.run('run-w', project: 'acme');
      await f.task(
        'task-failed',
        runId: 'run-w',
        stepId: 'review',
        status: TaskStatus.failed,
        completedAt: afterStart(5),
        configJson: {'_lastFailureKind': 'limit:stall', 'lastError': 'TASK-ERROR-TEXT'},
      );
      await f.event('event-gone', 'task-gone', TaskEventKind.taskError, afterStart(6), {'message': 'TASK-ERROR-TEXT'});
      await f.task('task-b', project: 'acme', status: TaskStatus.queued);
      await f.rawEvent('event-bad', 'task-b', TaskEventKind.statusChanged, afterStart(7), '{"trigger":"retry"');
      await f.rawEvent('event-not-object', 'task-b', TaskEventKind.taskError, afterStart(8), '["retry"]');

      final batch = await f.reader().read(projectId: 'acme', after: windowStart, until: afterStart(60));

      expect(
        [
          for (final signal in batch.signals)
            (signal.kind, signal.runId, signal.stepId, signal.failureKind, signal.text),
        ],
        [
          (ImprovementSignalKind.stepFailed, 'run-w', 'review', 'limit:stall', null),
          (ImprovementSignalKind.taskError, 'task-b', null, null, null),
        ],
      );
    });
  });

  test('600 signals give the newest 500, oldest first, marked truncated', () async {
    await withFixtures((f) async {
      await f.backend.transaction((tx) async {
        final feedback = ReviewFeedbackRepository(tx);
        for (var i = 0; i < 600; i++) {
          await feedback.append(
            ReviewFeedback(
              id: 'fb-${i.toString().padLeft(3, '0')}',
              taskId: 'task-$i',
              projectId: 'acme',
              resolution: ReviewFeedbackResolution.accept,
              resolver: const ReviewResolver(kind: ReviewResolverKind.admin, surface: 'web'),
              createdAt: afterStart(0).add(Duration(seconds: i + 1)),
            ),
          );
        }
      });

      final batch = await f.reader().read(projectId: 'acme', after: windowStart, until: afterStart(60));

      expect(batch.truncated, isTrue);
      expect(batch.signals.map((signal) => signal.runId), [for (var i = 100; i < 600; i++) 'task-$i']);
    });
  });

  test('callingRun places a caller by its task or its session, and refuses a chat session or two runs', () async {
    await withFixtures((f) async {
      await seedProjectSignals(f);
      final reader = f.reader();

      expect((await reader.callingRun(sessionId: 'session-r'))?.id, 'run-r');
      expect((await reader.callingRun(taskId: 'step-r'))?.id, 'run-r');
      expect((await reader.callingRun(taskId: 'step-r'))?.variablesJson['PROJECT'], 'acme');
      // A settled or standalone task, and a session with no agent execution, make no workflow step.
      expect(await reader.callingRun(taskId: 'task-c'), isNull);
      expect(await reader.callingRun(taskId: 'task-a'), isNull);
      expect(await reader.callingRun(sessionId: 'chat-session'), isNull);
      expect(await reader.callingRun(), isNull);

      await f.run('run-other', project: 'acme', status: WorkflowRunStatus.running);
      await f.task('step-other', runId: 'run-other', status: TaskStatus.running, sessionId: 'session-r');
      expect(await reader.callingRun(sessionId: 'session-r'), isNull);
      expect((await reader.callingRun(taskId: 'step-r', sessionId: 'session-r'))?.id, 'run-r');
    });
  });
}
