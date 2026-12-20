import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:test/test.dart';

void main() {
  Task createTask({
    TaskStatus status = TaskStatus.draft,
    Map<String, dynamic> configJson = const {},
    Map<String, dynamic>? worktreeJson,
    DateTime? startedAt,
    DateTime? completedAt,
  }) {
    return Task(
      id: 'task-1',
      title: 'Write task model',
      description: 'Implement the task domain model',
      status: status,
      goalId: 'goal-1',
      acceptanceCriteria: 'Tests pass',
      sessionId: 'session-1',
      configJson: configJson,
      worktreeJson: worktreeJson,
      createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
      startedAt: startedAt,
      completedAt: completedAt,
    );
  }

  group('origin', () {
    test('a 0.28.1 chat origin reads as its channel surface with recipient, session key and sender', () {
      final task = createTask(
        configJson: const {
          'origin': {
            'channelType': 'googlechat',
            'sessionKey': 'agent:main:group:googlechat:spaces%2FAAA',
            'recipientId': 'spaces/AAA',
            'contactId': 'users/42',
            'senderId': 'users/42',
            'senderDisplayName': 'Ada',
          },
        },
      );

      expect(
        task.origin,
        const RunOrigin(
          surface: 'googlechat',
          channelType: 'googlechat',
          recipientId: 'spaces/AAA',
          sessionKey: 'agent:main:group:googlechat:spaces%2FAAA',
          senderId: 'users/42',
        ),
      );
    });

    test('an absent origin, or one of no known shape, reads as unknown', () {
      for (final configJson in <Map<String, dynamic>>[
        const {},
        const {'origin': 'slack'},
        const {'origin': 7},
        const {
          'origin': {'recipientId': 'spaces/AAA'},
        },
        const {
          'origin': {'surface': 'carrier-pigeon'},
        },
        const {
          'origin': {'surface': 'slack', 'recipientId': 7},
        },
      ]) {
        expect(createTask(configJson: configJson).origin, RunOrigin.unknown, reason: '$configJson');
      }
    });

    test('a 0.28.1 origin naming no ChannelType keeps that name for provenance to refuse', () {
      final origin = createTask(
        configJson: const {
          'origin': {'channelType': 'bogus', 'sessionKey': 'agent:main:dm:bogus:x', 'recipientId': 'x'},
        },
      ).origin;

      expect(origin.surface, 'bogus');
      expect(origin.channelType, 'bogus');
      expect(origin.chat, isNotNull);
    });

    test('an origin with a surface reads through RunOrigin.fromJson', () {
      const stored = RunOrigin(surface: 'web', sessionKey: 'agent:main:web:s1');
      expect(createTask(configJson: {'origin': stored.toJson()}).origin, stored);
    });
  });

  group('Task', () {
    group('copyWith', () {
      test('copies with changed title', () {
        final task = createTask();
        final updated = task.copyWith(title: 'New title');

        expect(updated.title, 'New title');
        expect(updated.id, task.id);
        expect(updated.description, task.description);
        expect(updated.status, task.status);
      });

      test('copies with changed status', () {
        final task = createTask();
        final updated = task.copyWith(status: TaskStatus.queued);

        expect(updated.status, TaskStatus.queued);
        expect(updated.title, task.title);
        expect(updated.createdAt, task.createdAt);
      });

      test('preserves configJson by default', () {
        final task = createTask(configJson: const {'pushBackCount': 1});
        final updated = task.copyWith(title: 'Updated');

        expect(updated.configJson, {'pushBackCount': 1});
      });

      test('preserves a repository-derived legacy refusal', () {
        final task = Task(
          id: 'legacy',
          title: 'Legacy task',
          description: 'Persisted before upgrade',
          legacyRefusal: TaskLegacyRefusal.securityProfileUndeclared,
          createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
        );

        final updated = task.copyWith(title: 'Updated');

        expect(updated.legacyRefusal, TaskLegacyRefusal.securityProfileUndeclared);
        expect(updated.toJson(), isNot(contains('legacyRefusal')));
        expect(
          Task.fromJson({...updated.toJson(), 'legacyRefusal': 'securityProfileUndeclared'}).legacyRefusal,
          isNull,
        );
      });

      test('can clear nullable fields', () {
        final task = createTask(
          worktreeJson: const {'path': '/tmp/worktree'},
          startedAt: DateTime.parse('2026-03-10T10:05:00Z'),
          completedAt: DateTime.parse('2026-03-10T10:15:00Z'),
        );
        final updated = task.copyWith(
          goalId: null,
          acceptanceCriteria: null,
          sessionId: null,
          worktreeJson: null,
          startedAt: null,
          completedAt: null,
        );

        expect(updated.goalId, isNull);
        expect(updated.acceptanceCriteria, isNull);
        expect(updated.sessionId, isNull);
        expect(updated.worktreeJson, isNull);
        expect(updated.startedAt, isNull);
        expect(updated.completedAt, isNull);
      });

      test('copyWith-derived legacy agent execution ids use the task id', () {
        final task = Task(
          id: 'task-99',
          title: 'Minimal task',
          description: 'Describe the work',
          createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
        );

        final updated = task.copyWith(sessionId: 'session-1');

        expect(updated.agentExecutionId, 'legacy-ae:task-99');
        expect(updated.sessionId, 'session-1');
      });
    });

    group('worktree', () {
      test('exposes typed worktree values while preserving worktreeJson', () {
        final task = createTask(
          worktreeJson: const {'branch': 'feat/x', 'path': '/tmp/wt', 'createdAt': '2026-04-30T10:00:00Z'},
        );

        expect(task.worktreeJson?['branch'], 'feat/x');
        expect(task.worktree?.branch, 'feat/x');
        expect(task.worktree?.path, '/tmp/wt');
        expect(task.worktree?.createdAt, DateTime.parse('2026-04-30T10:00:00Z'));
      });

      test('returns null worktree for missing or unparseable values', () {
        final missing = createTask();
        final invalid = createTask(worktreeJson: const {'branch': 42, 'path': false, 'createdAt': 'not-a-date'});

        expect(missing.worktree, isNull);
        expect(invalid.worktree?.branch, isNull);
        expect(invalid.worktree?.path, isNull);
        expect(invalid.worktree?.createdAt, isNull);
      });
    });

    group('transition', () {
      test('draft to queued updates status', () {
        final task = createTask();
        final updated = task.transition(TaskStatus.queued, now: DateTime.parse('2026-03-10T10:05:00Z'));

        expect(updated.status, TaskStatus.queued);
        expect(updated.startedAt, isNull);
        expect(updated.completedAt, isNull);
      });

      test('queued to running sets startedAt', () {
        final task = createTask(status: TaskStatus.queued);
        final timestamp = DateTime.parse('2026-03-10T10:05:00Z');
        final updated = task.transition(TaskStatus.running, now: timestamp);

        expect(updated.status, TaskStatus.running);
        expect(updated.startedAt, timestamp);
        expect(updated.completedAt, isNull);
      });

      test('running to review does not set completedAt', () {
        final startedAt = DateTime.parse('2026-03-10T10:05:00Z');
        final task = createTask(status: TaskStatus.running, startedAt: startedAt);
        final updated = task.transition(TaskStatus.review, now: DateTime.parse('2026-03-10T10:10:00Z'));

        expect(updated.status, TaskStatus.review);
        expect(updated.startedAt, startedAt);
        expect(updated.completedAt, isNull);
      });

      test('review to accepted sets completedAt', () {
        final task = createTask(status: TaskStatus.review, startedAt: DateTime.parse('2026-03-10T10:05:00Z'));
        final timestamp = DateTime.parse('2026-03-10T10:15:00Z');
        final updated = task.transition(TaskStatus.accepted, now: timestamp);

        expect(updated.status, TaskStatus.accepted);
        expect(updated.completedAt, timestamp);
      });

      test('review to running counts each push-back exactly once', () {
        final task = createTask(status: TaskStatus.review, configJson: const {'pushBackCount': 1});
        final running = task.transition(TaskStatus.running);
        expect(running.configJson['pushBackCount'], 2);
        expect(running.transition(TaskStatus.review).transition(TaskStatus.running).configJson['pushBackCount'], 3);
      });

      test('review to queued increments pushBackCount', () {
        final task = createTask(
          status: TaskStatus.review,
          configJson: const {'pushBackCount': 1},
          startedAt: DateTime.parse('2026-03-10T10:05:00Z'),
          completedAt: DateTime.parse('2026-03-10T10:10:00Z'),
        );
        final updated = task.transition(TaskStatus.queued, now: DateTime.parse('2026-03-10T10:12:00Z'));
        final updatedAgain = updated
            .transition(TaskStatus.running, now: DateTime.parse('2026-03-10T10:13:00Z'))
            .transition(TaskStatus.review, now: DateTime.parse('2026-03-10T10:14:00Z'))
            .transition(TaskStatus.queued, now: DateTime.parse('2026-03-10T10:15:00Z'));

        expect(updated.configJson['pushBackCount'], 2);
        expect(updatedAgain.configJson['pushBackCount'], 3);
      });

      test('review to queued clears completedAt', () {
        final task = createTask(status: TaskStatus.review, completedAt: DateTime.parse('2026-03-10T10:10:00Z'));
        final updated = task.transition(TaskStatus.queued, now: DateTime.parse('2026-03-10T10:11:00Z'));

        expect(updated.completedAt, isNull);
      });

      test('interrupted to queued preserves startedAt', () {
        final startedAt = DateTime.parse('2026-03-10T10:05:00Z');
        final task = createTask(
          status: TaskStatus.interrupted,
          startedAt: startedAt,
          completedAt: DateTime.parse('2026-03-10T10:09:00Z'),
        );
        final updated = task.transition(TaskStatus.queued, now: DateTime.parse('2026-03-10T10:10:00Z'));

        expect(updated.startedAt, startedAt);
        expect(updated.completedAt, isNull);
      });

      test('interrupted to queued to running refreshes startedAt on resume', () {
        final initialStartedAt = DateTime.parse('2026-03-10T10:05:00Z');
        final requeuedAt = DateTime.parse('2026-03-10T10:10:00Z');
        final resumedAt = DateTime.parse('2026-03-10T10:12:00Z');
        final task = createTask(
          status: TaskStatus.interrupted,
          startedAt: initialStartedAt,
          completedAt: DateTime.parse('2026-03-10T10:09:00Z'),
        );

        final requeued = task.transition(TaskStatus.queued, now: requeuedAt);
        final resumed = requeued.transition(TaskStatus.running, now: resumedAt);

        expect(requeued.startedAt, initialStartedAt);
        expect(requeued.completedAt, isNull);
        expect(resumed.startedAt, resumedAt);
        expect(resumed.completedAt, isNull);
      });

      test('running to failed sets completedAt', () {
        final task = createTask(status: TaskStatus.running);
        final timestamp = DateTime.parse('2026-03-10T10:10:00Z');
        final updated = task.transition(TaskStatus.failed, now: timestamp);

        expect(updated.status, TaskStatus.failed);
        expect(updated.completedAt, timestamp);
      });

      test('running to cancelled sets completedAt', () {
        final task = createTask(status: TaskStatus.running);
        final timestamp = DateTime.parse('2026-03-10T10:10:00Z');
        final updated = task.transition(TaskStatus.cancelled, now: timestamp);

        expect(updated.status, TaskStatus.cancelled);
        expect(updated.completedAt, timestamp);
      });

      test('invalid transition throws StateError', () {
        final task = createTask();

        expect(() => task.transition(TaskStatus.running), throwsStateError);
      });

      test('transition from terminal throws StateError', () {
        final task = createTask(status: TaskStatus.accepted);

        expect(() => task.transition(TaskStatus.queued), throwsStateError);
      });
    });

    group('JSON serialization', () {
      test('round-trips through toJson and fromJson', () {
        final task = createTask(
          status: TaskStatus.review,
          configJson: const {'pushBackCount': 2, 'budget': 1000},
          worktreeJson: const {'path': '/tmp/worktree'},
          startedAt: DateTime.parse('2026-03-10T10:05:00Z'),
          completedAt: DateTime.parse('2026-03-10T10:15:00Z'),
        );
        final restored = Task.fromJson(task.toJson());

        expect(restored.toJson(), equals(task.toJson()));
      });

      test('toJson omits null optional fields', () {
        final task = Task(
          id: 'task-1',
          title: 'Minimal task',
          description: 'Describe the work',
          createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
        );
        final json = task.toJson();

        expect(json.containsKey('goalId'), isFalse);
        expect(json.containsKey('acceptanceCriteria'), isFalse);
        expect(json.containsKey('agentExecution'), isFalse);
        expect(json.containsKey('worktreeJson'), isFalse);
        expect(json.containsKey('startedAt'), isFalse);
        expect(json.containsKey('completedAt'), isFalse);
      });

      test('fromJson defaults configJson to empty map when null', () {
        final task = Task.fromJson({
          'id': 'task-1',
          'title': 'Task',
          'description': 'Describe the work',
          'status': 'draft',
          'configJson': null,
          'createdAt': '2026-03-10T10:00:00Z',
        });

        expect(task.configJson, isEmpty);
      });

      test('fromJson throws FormatException when status is missing', () {
        expect(
          () => Task.fromJson({
            'id': 'task-1',
            'title': 'Task',
            'description': 'Describe the work',
            'configJson': const {},
            'createdAt': '2026-03-10T10:00:00Z',
          }),
          throwsFormatException,
        );
      });

      group('projectId', () {
        test('toJson includes projectId when set', () {
          final task = Task(
            id: 'task-1',
            title: 'T',
            description: 'D',
            createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
            projectId: 'my-project',
          );
          expect(task.toJson()['projectId'], equals('my-project'));
        });

        test('toJson omits projectId when null', () {
          final task = Task(
            id: 'task-1',
            title: 'T',
            description: 'D',
            createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
          );
          expect(task.toJson().containsKey('projectId'), isFalse);
        });

        test('fromJson parses projectId when present', () {
          final task = Task.fromJson({
            'id': 'task-1',
            'title': 'T',
            'description': 'D',
            'status': 'draft',
            'configJson': const {},
            'createdAt': '2026-03-10T10:00:00Z',
            'projectId': 'my-project',
          });
          expect(task.projectId, equals('my-project'));
        });

        test('fromJson defaults projectId to null when absent', () {
          final task = Task.fromJson({
            'id': 'task-1',
            'title': 'T',
            'description': 'D',
            'status': 'draft',
            'configJson': const {},
            'createdAt': '2026-03-10T10:00:00Z',
          });
          expect(task.projectId, isNull);
        });

        test('copyWith sets projectId', () {
          final task = createTask();
          final updated = task.copyWith(projectId: 'my-project');
          expect(updated.projectId, equals('my-project'));
          expect(updated.id, equals(task.id));
        });

        test('copyWith clears projectId with null sentinel', () {
          final task = Task(
            id: 'task-1',
            title: 'T',
            description: 'D',
            createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
            projectId: 'my-project',
          );
          final updated = task.copyWith(projectId: null);
          expect(updated.projectId, isNull);
        });

        test('copyWith without projectId preserves existing value', () {
          final task = Task(
            id: 'task-1',
            title: 'T',
            description: 'D',
            createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
            projectId: 'my-project',
          );
          final updated = task.copyWith(title: 'Changed');
          expect(updated.projectId, equals('my-project'));
        });
      });

      test('fromJson parses status and type enums', () {
        final task = Task.fromJson({
          'id': 'task-1',
          'title': 'Task',
          'description': 'Describe the work',
          'status': 'running',
          'configJson': const {},
          'createdAt': '2026-03-10T10:00:00Z',
        });

        expect(task.status, TaskStatus.running);
      });

      group('workflowRunId and stepIndex', () {
        test('toJson nests workflowStepExecution when hydrated', () {
          final task = Task(
            id: 'task-1',
            title: 'T',
            description: 'D',
            createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
            workflowStepExecution: const WorkflowStepExecution(
              taskId: 'task-1',
              agentExecutionId: 'ae-1',
              workflowRunId: 'run-42',
              stepIndex: 2,
              stepId: 'implement',
              stepType: 'coding',
            ),
          );
          final json = task.toJson();
          expect(json['workflowStepExecution'], containsPair('workflowRunId', 'run-42'));
          expect(json['workflowStepExecution'], containsPair('stepIndex', 2));
        });

        test('toJson omits workflowStepExecution when not hydrated', () {
          final task = createTask();
          final json = task.toJson();
          expect(json.containsKey('workflowStepExecution'), isFalse);
        });

        test('toJson omits workflowStepExecution when only bare workflowRunId/stepIndex are passed', () {
          final task = Task(
            id: 'task-1',
            title: 'T',
            description: 'D',
            createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
            workflowRunId: 'run-42',
            stepIndex: 2,
          );
          final json = task.toJson();
          expect(
            json.containsKey('workflowStepExecution'),
            isFalse,
            reason: 'Task.toJson must not fabricate workflowStepExecution from legacy flat fields',
          );
        });

        test('fromJson parses workflowRunId and stepIndex', () {
          final task = Task.fromJson({
            'id': 'task-1',
            'title': 'T',
            'description': 'D',
            'status': 'draft',
            'configJson': const {},
            'createdAt': '2026-03-10T10:00:00Z',
            'workflowStepExecution': {
              'taskId': 'task-1',
              'agentExecutionId': 'ae-1',
              'workflowRunId': 'run-42',
              'stepIndex': 3,
              'stepId': 'implement',
              'stepType': 'coding',
            },
          });
          expect(task.workflowRunId, 'run-42');
          expect(task.stepIndex, 3);
        });

        test('fromJson defaults workflowRunId and stepIndex to null when absent', () {
          final task = Task.fromJson({
            'id': 'task-1',
            'title': 'T',
            'description': 'D',
            'status': 'draft',
            'configJson': const {},
            'createdAt': '2026-03-10T10:00:00Z',
          });
          expect(task.workflowRunId, isNull);
          expect(task.stepIndex, isNull);
        });

        test('copyWith sets workflowRunId and stepIndex', () {
          final task = createTask();
          final updated = task.copyWith(workflowRunId: 'run-1', stepIndex: 0);
          expect(updated.workflowRunId, 'run-1');
          expect(updated.stepIndex, 0);
        });

        test('copyWith clears workflowRunId to null', () {
          final task = Task(
            id: 'task-1',
            title: 'T',
            description: 'D',
            createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
            workflowRunId: 'run-1',
            stepIndex: 1,
          );
          final updated = task.copyWith(workflowRunId: null, stepIndex: null);
          expect(updated.workflowRunId, isNull);
          expect(updated.stepIndex, isNull);
        });

        test('copyWith without workflow fields preserves existing values', () {
          final task = Task(
            id: 'task-1',
            title: 'T',
            description: 'D',
            createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
            workflowRunId: 'run-1',
            stepIndex: 2,
          );
          final updated = task.copyWith(title: 'Changed');
          expect(updated.workflowRunId, 'run-1');
          expect(updated.stepIndex, 2);
        });
      });

      test('toJson nests hydrated agent execution and workflow step execution', () {
        final task = Task(
          id: 'task-1',
          title: 'T',
          description: 'D',
          createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
          sessionId: 'sess-1',
          provider: 'codex',
          model: 'gpt-5.4',
          maxTokens: 50000,
          workflowStepExecution: const WorkflowStepExecution(
            taskId: 'task-1',
            agentExecutionId: 'ae-1',
            workflowRunId: 'run-1',
            stepIndex: 4,
            stepId: 'implement',
            stepType: 'coding',
          ),
        );

        final json = task.toJson();

        expect(json.containsKey('sessionId'), isFalse);
        expect(json.containsKey('provider'), isFalse);
        expect(json.containsKey('maxTokens'), isFalse);
        expect(json.containsKey('workflowRunId'), isFalse);
        expect(json.containsKey('stepIndex'), isFalse);
        expect(json['agentExecution'], containsPair('sessionId', 'sess-1'));
        expect(json['agentExecution'], containsPair('provider', 'codex'));
        expect(json['agentExecution'], containsPair('model', 'gpt-5.4'));
        expect(json['agentExecution'], containsPair('budgetTokens', 50000));
        expect(json['workflowStepExecution'], containsPair('workflowRunId', 'run-1'));
        expect(json['workflowStepExecution'], containsPair('stepIndex', 4));
        expect(json['workflowStepExecution'], containsPair('stepId', 'implement'));
      });

      test('toJson does not synthesize workflowStepExecution from bare flat fields', () {
        final task = Task(
          id: 'task-1',
          title: 'T',
          description: 'D',
          createdAt: DateTime.parse('2026-03-10T10:00:00Z'),
          workflowRunId: 'run-1',
          stepIndex: 4,
        );

        final json = task.toJson();

        expect(
          json.containsKey('workflowStepExecution'),
          isFalse,
          reason:
              'workflowStepExecution must be emitted only from hydrated WSE, never fabricated from legacy flat fields',
        );
      });

      test('fromJson parses nested agent execution and workflow step execution', () {
        final task = Task.fromJson({
          'id': 'task-1',
          'title': 'T',
          'description': 'D',
          'status': 'draft',
          'configJson': const {},
          'createdAt': '2026-03-10T10:00:00Z',
          'agentExecution': {
            'id': 'ae-1',
            'sessionId': 'sess-1',
            'provider': 'codex',
            'model': 'gpt-5.4',
            'budgetTokens': 50000,
          },
          'workflowStepExecution': {
            'taskId': 'task-1',
            'agentExecutionId': 'ae-1',
            'workflowRunId': 'run-1',
            'stepIndex': 2,
            'stepId': 'implement',
            'stepType': 'coding',
          },
        });

        expect(task.sessionId, 'sess-1');
        expect(task.provider, 'codex');
        expect(task.model, 'gpt-5.4');
        expect(task.maxTokens, 50000);
        expect(task.workflowRunId, 'run-1');
        expect(task.stepIndex, 2);
        expect(task.agentExecution?.id, 'ae-1');
        expect(task.workflowStepExecution?.stepId, 'implement');
      });

      test('fromJson ignores legacy flattened task execution fields', () {
        final task = Task.fromJson({
          'id': 'task-1',
          'title': 'Legacy',
          'description': 'Legacy shape',
          'status': 'draft',
          'configJson': const {},
          'createdAt': '2026-03-10T10:00:00Z',
          'sessionId': 'legacy-session',
          'provider': 'codex',
          'maxTokens': 50000,
          'workflowRunId': 'run-legacy',
          'stepIndex': 1,
        });

        expect(task.sessionId, isNull);
        expect(task.provider, isNull);
        expect(task.maxTokens, isNull);
        expect(task.workflowRunId, isNull);
        expect(task.stepIndex, isNull);
      });
    });
  });
}
