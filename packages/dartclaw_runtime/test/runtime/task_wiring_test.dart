import 'package:dartclaw_runtime/src/runtime/task_wiring.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:test/test.dart';

void main() {
  group('buildAutoAcceptCallback', () {
    test('returns null unless completion action is accept', () {
      expect(
        buildAutoAcceptCallback(
          completionAction: 'review',
          reviewTask: (_, _, {required trigger, required resolver}) async => throw UnimplementedError(),
        ),
        isNull,
      );
    });

    test('execution-surface hold logs a hold without failing auto-accept', () async {
      final callback = buildAutoAcceptCallback(
        completionAction: 'accept',
        reviewTask: (_, _, {required trigger, required resolver}) async =>
            const ReviewExecutionSurfaceHold(taskId: 'task-1', paths: ['.mcp.json']),
      );
      await expectLater(callback!('task-1'), completes);
    });

    test('throws when review returns a merge conflict', () async {
      final callback = buildAutoAcceptCallback(
        completionAction: 'accept',
        reviewTask: (_, _, {required trigger, required resolver}) async => const ReviewMergeConflict(
          taskId: 'task-1',
          taskTitle: 'Fix login',
          conflictingFiles: ['lib/main.dart'],
          details: 'Automatic merge failed',
        ),
      );

      expect(callback, isNotNull);
      await expectLater(
        callback!('task-1'),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            allOf(contains('task-1'), contains('merge conflict'), contains('lib/main.dart')),
          ),
        ),
      );
    });

    test('throws when review returns not found', () async {
      final callback = buildAutoAcceptCallback(
        completionAction: 'accept',
        reviewTask: (_, _, {required trigger, required resolver}) async => const ReviewNotFound('task-1'),
      );

      await expectLater(
        callback!('task-1'),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('no task found'))),
      );
    });

    test('throws when review returns invalid transition', () async {
      final callback = buildAutoAcceptCallback(
        completionAction: 'accept',
        reviewTask: (_, _, {required trigger, required resolver}) async => const ReviewInvalidTransition(
          taskId: 'task-1',
          oldStatus: TaskStatus.failed,
          targetStatus: TaskStatus.accepted,
          currentStatus: TaskStatus.failed,
        ),
      );

      await expectLater(
        callback!('task-1'),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('not in review'))),
      );
    });

    test('throws when review returns invalid request', () async {
      final callback = buildAutoAcceptCallback(
        completionAction: 'accept',
        reviewTask: (_, _, {required trigger, required resolver}) async =>
            const ReviewInvalidRequest('unknown action', field: 'action'),
      );

      await expectLater(
        callback!('task-1'),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('unknown action'))),
      );
    });

    test('throws when review returns action failed', () async {
      final callback = buildAutoAcceptCallback(
        completionAction: 'accept',
        reviewTask: (_, _, {required trigger, required resolver}) async =>
            const ReviewActionFailed('git push rejected'),
      );

      await expectLater(
        callback!('task-1'),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('git push rejected'))),
      );
    });

    test('accepts as the system resolver', () async {
      final calls = <(String, String, String, ReviewResolverKind, String)>[];
      final callback = buildAutoAcceptCallback(
        completionAction: 'accept',
        reviewTask: (taskId, action, {required trigger, required resolver}) async {
          calls.add((taskId, action, trigger, resolver.kind, resolver.surface));
          return ReviewSuccess(
            Task(id: taskId, title: 'Fix login', description: 'Fix login', createdAt: DateTime.utc(2026, 3, 25)),
          );
        },
      );

      await callback!('task-1');

      expect(calls, [('task-1', 'accept', 'auto_accept', ReviewResolverKind.system, 'system')]);
    });

    test('allows successful reviews to complete', () async {
      final callback = buildAutoAcceptCallback(
        completionAction: 'accept',
        reviewTask: (_, _, {required trigger, required resolver}) async => ReviewSuccess(
          Task(id: 'task-1', title: 'Fix login', description: 'Fix login', createdAt: DateTime.utc(2026, 3, 25)),
        ),
      );

      expect(callback, isNotNull);
      await expectLater(callback!('task-1'), completes);
    });
  });
}
