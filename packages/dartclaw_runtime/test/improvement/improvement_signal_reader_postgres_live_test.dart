@Tags(['integration'])
library;

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show ImprovementSignalBatch, ImprovementSignalReader;
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';
import 'improvement_fixtures.dart';

void main() {
  Future<void> withFixtures(Future<void> Function(ImprovementFixtures f) body) =>
      withPostgresBackend((backend, _) async {
        await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
        await body(ImprovementFixtures(backend));
      });

  List<Object?> shape(ImprovementSignalBatch batch) => [
    for (final signal in batch.signals)
      (signal.kind, signal.run.id, signal.run.kind, signal.taskId, signal.stepId, signal.text),
  ];

  test("scenario S01: the project's five trusted signals after the watermark, oldest first, mapped to runs", () async {
    await withFixtures((f) async {
      await seedScenarioS01(f);
      final until = afterT(60);

      final batch = await f.reader().read(projectId: 'acme', after: watermarkT, until: until);

      expect(shape(batch), [
        (ImprovementSignalKind.feedback, 'task-a', CitedRunKind.task, 'task-a', null, 'Read the skills first'),
        (ImprovementSignalKind.feedback, 'run-w', CitedRunKind.workflow, null, 'plan-approval', 'Split the migration'),
        (ImprovementSignalKind.runFailed, 'run-f', CitedRunKind.workflow, null, null, null),
        (ImprovementSignalKind.taskError, 'run-w', CitedRunKind.workflow, 'task-c', 'implement', null),
        (ImprovementSignalKind.taskRetry, 'task-b', CitedRunKind.task, 'task-b', null, null),
      ]);
      expect(batch.signals.map((signal) => signal.id), [
        'feedback:fb-push-back',
        'feedback:fb-gate',
        'run_failed:run-f',
        'task_error:event-c-error',
        'task_retry:event-b-retry',
      ]);
      expect(batch.signals.first.resolution, 'push_back');
      expect(batch.signals[1].resolution, 'changes_requested');
      expect(batch.signals.map((signal) => signal.at), [
        afterT(1),
        afterT(2),
        afterT(10),
        afterT(11),
        afterT(12).add(const Duration(seconds: 1)),
      ]);
      expect(batch.signals.map((signal) => signal.at.isUtc), everyElement(isTrue));
      expect(batch.aliases, {'task-c': 'run-w'});
      expect(batch.runs.keys, unorderedEquals(['task-a', 'run-w', 'run-f', 'task-b']));
      expect(batch.runs['run-w']!.signalAt, afterT(11));
      expect((batch.truncated, batch.readUntil), (false, until));
    });
  });

  test(
    'scenario S02: no error text, no other resolver kind, no other project and nothing at or before after',
    () async {
      await withFixtures((f) async {
        await seedScenarioS01(f);
        final batch = await f.reader().read(projectId: 'acme', after: watermarkT, until: afterT(60));

        final rendered = [
          for (final signal in batch.signals) [signal.id, signal.text, signal.failureKind, signal.resolution].join('|'),
        ].join('\n');
        for (final text in leakedText) {
          expect(rendered, isNot(contains(text)), reason: text);
        }
        for (final kind in ['channel', 'agent', 'system', 'unknown']) {
          expect(batch.signals.map((signal) => signal.id), isNot(contains('feedback:fb-$kind')));
        }
        for (final signal in batch.signals.where((signal) => signal.kind != ImprovementSignalKind.feedback)) {
          expect(signal.text, isNull, reason: signal.id);
        }

        // A signal exactly at `after` is already read; one exactly at `until` is inside.
        final edges = await f.reader().read(projectId: 'acme', after: afterT(1), until: afterT(10));
        expect(edges.signals.map((signal) => signal.id), ['feedback:fb-gate', 'run_failed:run-f']);
      });
    },
  );

  test('a failed workflow step carries its recorded failure kind; deleted tasks and invalid details neither throw '
      'nor leak', () async {
    await withFixtures((f) async {
      await f.run('run-w', project: 'acme');
      await f.task(
        'task-failed',
        runId: 'run-w',
        stepId: 'review',
        status: TaskStatus.failed,
        completedAt: afterT(5),
        configJson: {'_lastFailureKind': 'limit:stall', 'lastError': 'TASK-ERROR-TEXT'},
      );
      await f.event('event-gone', 'task-gone', TaskEventKind.taskError, afterT(6), {'message': 'TASK-ERROR-TEXT'});
      await f.task('task-b', project: 'acme', status: TaskStatus.queued);
      await f.rawEvent('event-bad', 'task-b', TaskEventKind.statusChanged, afterT(7), '{"trigger":"retry"');
      await f.rawEvent('event-not-object', 'task-b', TaskEventKind.taskError, afterT(8), '["retry"]');

      final batch = await f.reader().read(projectId: 'acme', until: afterT(60));

      expect(
        [
          for (final signal in batch.signals)
            (signal.id, signal.run.id, signal.stepId, signal.failureKind, signal.text),
        ],
        [
          ('step_failed:task-failed', 'run-w', 'review', 'limit:stall', null),
          ('task_error:event-not-object', 'task-b', null, null, null),
        ],
      );
      expect(batch.aliases, {'task-failed': 'run-w'});
    });
  });

  test('600 signals give 500 that end on a whole timestamp, and the read ends at the last supplied', () async {
    await withFixtures((f) async {
      final base = afterT(0);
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
              createdAt: base.add(Duration(seconds: i)),
            ),
          );
        }
      });
      final until = afterT(60);
      final whole = await f.reader().read(projectId: 'acme', until: until);
      expect(whole.signals, hasLength(ImprovementSignalReader.maxSignals));
      expect((whole.truncated, whole.readUntil), (true, base.add(const Duration(seconds: 499))));
      expect(whole.signals.first.id, 'feedback:fb-000');

      // Three signals share the boundary timestamp: none of them is supplied, and the next read starts with them.
      await f.backend.execute(
        "UPDATE review_feedback SET created_at = (SELECT created_at FROM review_feedback WHERE id = 'fb-498') "
        "WHERE id IN ('fb-499', 'fb-500')",
      );
      final split = await f.reader().read(projectId: 'acme', until: until);
      expect(split.signals, hasLength(498));
      expect((split.truncated, split.readUntil), (true, base.add(const Duration(seconds: 497))));
      final next = await f.reader().read(projectId: 'acme', after: split.readUntil, until: until);
      expect(next.signals.take(3).map((signal) => signal.id), [
        'feedback:fb-498',
        'feedback:fb-499',
        'feedback:fb-500',
      ]);
      expect((next.truncated, next.signals.length), (false, 102));
    });
  });

  test('callingRun places a caller by its task or its session, and refuses a chat session or two runs', () async {
    await withFixtures((f) async {
      await seedScenarioS01(f);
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
