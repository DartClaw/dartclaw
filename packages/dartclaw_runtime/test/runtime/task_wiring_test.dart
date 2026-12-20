import 'dart:io';

import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_runtime/src/runtime/task_wiring.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart'
    show
        InMemoryTaskRepository,
        InMemoryTemporalKnowledgeGraphService,
        RecordingReviewFeedbackRepository,
        openPreparedTaskBackend;
import 'package:test/test.dart';

import '../task/channel_notification_test_support.dart';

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
  group('channel review handler', () {
    late Directory tempDir;
    late EventBus eventBus;
    late RecordingReviewFeedbackRepository feedback;
    late StorageWiring storage;
    late TaskWiring wiring;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('dartclaw_task_wiring_review_');
      eventBus = EventBus();
      feedback = RecordingReviewFeedbackRepository();
      final config = DartclawConfig(
        server: ServerConfig(dataDir: tempDir.path),
        governance: const GovernanceConfig(adminSenders: ['users/admin']),
      );
      storage = StorageWiring(
        config: config,
        eventBus: eventBus,
        taskBackendFactory: (_) async => openPreparedTaskBackend(),
        taskBackendIsPrepared: true,
        taskRepositoryFactory: (_) => InMemoryTaskRepository(),
        reviewFeedbackRepositoryFactory: (_) => feedback,
        knowledgeGraphFactory: (_) => InMemoryTemporalKnowledgeGraphService(),
        exitFn: (code) => throw StateError('exit($code)'),
      );
      await storage.wire();
      wiring = TaskWiring(
        config: config,
        dataDir: tempDir.path,
        runtimeCwd: tempDir.path,
        localRepositoryDir: tempDir.path,
        eventBus: eventBus,
        storage: storage,
      );
      await wiring.wirePreServer();
      wiring.setPushBackFeedbackDelivery(null, workAuthority: loadedNotificationOrigin);
    });

    tearDown(() async {
      await wiring.dispose();
      await storage.dispose();
      await eventBus.dispose();
      tempDir.deleteSync(recursive: true);
    });

    Future<void> rejectFrom(String taskId, String sender) async {
      final tasks = storage.taskService;
      await tasks.create(
        id: taskId,
        title: 'Fix login',
        description: 'Fix login',
        origin: testWorkOrigin(ChannelType.googlechat, 'spaces/TEAM'),
      );
      for (final status in [TaskStatus.queued, TaskStatus.running, TaskStatus.review]) {
        await tasks.transition(taskId, status);
      }
      final result = await wiring.reviewHandler(
        taskId,
        'reject',
        channelType: 'googlechat',
        senderId: sender,
        route: const (channelType: 'googlechat', recipientId: 'spaces/TEAM', threadId: null),
      );
      expect(result, isA<ChannelReviewSuccess>());
    }

    List<(String?, ReviewResolverKind, String?)> rows() => [
      for (final row in feedback.appended) (row.taskId, row.resolver.kind, row.resolver.id),
    ];

    test('records a sender governance.admin_senders lists as admin and any other as channel', () async {
      await rejectFrom('task-admin', 'users/admin');
      await rejectFrom('task-member', 'users/member');

      expect(rows(), [
        ('task-admin', ReviewResolverKind.admin, 'users/admin'),
        ('task-member', ReviewResolverKind.channel, 'users/member'),
      ]);
    });

    test('keeps the admin list when the push-back delivery rebuilds it', () async {
      wiring.setPushBackFeedbackDelivery(
        ({required task, required feedback}) async {},
        workAuthority: loadedNotificationOrigin,
      );

      await rejectFrom('task-admin', 'users/admin');
      await rejectFrom('task-member', 'users/member');

      expect(rows(), [
        ('task-admin', ReviewResolverKind.admin, 'users/admin'),
        ('task-member', ReviewResolverKind.channel, 'users/member'),
      ]);
    });
  });
}
