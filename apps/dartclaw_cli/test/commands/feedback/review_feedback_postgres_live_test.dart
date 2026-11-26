@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/feedback/feedback_list_command.dart';
import 'package:dartclaw_client/dartclaw_client.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/templates/sidebar.dart';
import 'package:dartclaw_runtime/src/web/pages/tasks_page.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';

import '../../../../../packages/dartclaw_core/test/storage/postgres_live_support.dart';

void main() {
  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);

  test('a web push-back and a web accept are listed by the CLI, newest first, as a table and as JSON', () async {
    await _withReviewStack((stack) async {
      final id = await stack.inReview('Add retry to sync', projectId: 'acme');

      final pushedAt = DateTime.now().toUtc();
      final pushed = await stack.review(
        id,
        "action=push_back&comment=${Uri.encodeQueryComponent("Read the project's skills first")}",
      );
      expect(pushed.headers['HX-Location'], '/tasks');
      expect((await stack.tasks.get(id))!.status, TaskStatus.running);
      await stack.tasks.transition(id, TaskStatus.review);
      final acceptedAt = DateTime.now().toUtc();
      final accepted = await stack.review(id, 'action=accept');
      final doneAt = DateTime.now().toUtc();
      expect(accepted.headers['HX-Location'], '/tasks');
      expect((await stack.tasks.get(id))!.status, TaskStatus.accepted);

      final rows = jsonDecode((await stack.cli(['list', '--task', id, '--json'])).join('\n')) as List;
      expect(rows.map((row) => (row['resolution'], row['text'])), [
        ('accept', ''),
        ('push_back', "Read the project's skills first"),
      ]);
      for (final row in rows.cast<Map<String, dynamic>>()) {
        expect(
          (row['resolver']['kind'], row['surface'], row['projectId'], row['taskId']),
          ('admin', 'web', 'acme', id),
        );
      }
      final pushedRowAt = DateTime.parse(rows[1]['createdAt'] as String);
      final acceptedRowAt = DateTime.parse(rows[0]['createdAt'] as String);
      expect(pushedRowAt.isBefore(pushedAt), isFalse);
      expect(pushedRowAt.isAfter(acceptedAt), isFalse);
      expect(acceptedRowAt.isBefore(acceptedAt), isFalse);
      expect(acceptedRowAt.isAfter(doneAt), isFalse);

      final table = await stack.cli(['list', '--task', id]);
      expect(table, hasLength(3));
      expect(table[1], contains('accept'));
      expect(table[2], contains('push_back'));
      expect(table[2], contains("Read the project's skills first"));
      for (final line in table.skip(1)) {
        expect(line, allOf(contains('admin'), contains('web'), contains('acme')));
      }
    });
  });

  test('a web reject keeps its comment', () async {
    await _withReviewStack((stack) async {
      final id = await stack.inReview('Move the parser');

      await stack.review(id, 'action=reject&comment=Wrong+module');

      expect((await stack.tasks.get(id))!.status, TaskStatus.rejected);
      final rows = jsonDecode((await stack.cli(['list', '--task', id, '--json'])).join('\n')) as List;
      expect(rows.map((row) => (row['resolution'], row['text'])), [('reject', 'Wrong module')]);
    });
  });

  test('a review whose row cannot be written does not take effect, and succeeds once it can', () async {
    await _withReviewStack((stack) async {
      final id = await stack.inReview('Add retry to sync');
      final before = await stack.snapshot(id);
      await stack.backend.execute('ALTER TABLE review_feedback RENAME TO review_feedback_away');
      try {
        for (final body in ['action=accept', 'action=push_back&comment=Add+a+test']) {
          final response = await stack.review(id, body);
          final page = await response.readAsString();

          expect(response.statusCode, 200, reason: body);
          expect(response.headers['HX-Trigger'], contains('Review action failed'), reason: body);
          expect(page, contains('Add retry to sync'), reason: body);
          expect(await stack.snapshot(id), before, reason: body);
        }
      } finally {
        await stack.backend.execute('ALTER TABLE review_feedback_away RENAME TO review_feedback');
      }
      expect(await stack.feedback.list(const ReviewFeedbackFilter()), isEmpty);

      await stack.review(id, 'action=accept');

      expect((await stack.tasks.get(id))!.status, TaskStatus.accepted);
      final rows = jsonDecode((await stack.cli(['list', '--task', id, '--json'])).join('\n')) as List;
      expect(rows.map((row) => row['resolution']), ['accept']);
    });
  });

  test('deleting a task keeps its feedback rows', () async {
    await _withReviewStack((stack) async {
      final id = await stack.inReview('Add retry to sync');
      await stack.review(id, 'action=push_back&comment=Add+a+test');
      await stack.tasks.transition(id, TaskStatus.review);
      await stack.review(id, 'action=accept');

      await stack.tasks.delete(id);

      expect(await stack.tasks.get(id), isNull);
      final rows = jsonDecode((await stack.cli(['list', '--task', id, '--json'])).join('\n')) as List;
      expect(rows.map((row) => row['resolution']), ['accept', 'push_back']);
    });
  });
}

Future<void> _withReviewStack(Future<void> Function(_ReviewStack stack) body) =>
    withPostgresBackend((backend, namespace) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: namespace);
      final events = TaskEventService(backend);
      final recorder = TaskEventRecorder(eventService: events);
      final feedback = ReviewFeedbackRepository(backend);
      final tasks = TaskService(
        DatabaseTaskRepository(backend),
        agentExecutionRepository: DatabaseAgentExecutionRepository(backend),
        executionTransactor: DatabaseExecutionRepositoryTransactor(backend),
        eventRecorder: recorder,
        reviewFeedback: feedback,
      );
      final actions = TaskActionService(
        tasks: tasks,
        reviewService: TaskReviewService(tasks: tasks, eventRecorder: recorder),
      );
      final server = await shelf_io.serve(reviewFeedbackRoutes(feedback).call, InternetAddress.loopbackIPv4, 0);
      try {
        await body(
          _ReviewStack(
            backend: backend,
            tasks: tasks,
            events: events,
            feedback: feedback,
            context: PageContext(
              sessions: _UnusedSessions(),
              taskService: tasks,
              taskActionService: actions,
              taskEventService: events,
              sidebarData: () async => _emptySidebar,
              restartBannerHtml: () => '',
              buildNavItems: ({required String activePage}) => [],
            ),
            server: Uri.parse('http://${server.address.host}:${server.port}'),
          ),
        );
      } finally {
        await server.close(force: true);
      }
    });

final class _ReviewStack {
  new({
    required this.backend,
    required this.tasks,
    required this.events,
    required this.feedback,
    required this.context,
    required this.server,
  });

  final PostgresBackend backend;
  final TaskService tasks;
  final TaskEventService events;
  final ReviewFeedbackRepository feedback;
  final PageContext context;
  final Uri server;
  var _created = 0;

  Future<String> inReview(String title, {String? projectId}) async {
    final id = 'task-${_created++}';
    await tasks.create(id: id, title: title, description: 'Review it.', projectId: projectId, autoStart: true);
    await tasks.transition(id, TaskStatus.running);
    await tasks.transition(id, TaskStatus.review);
    return id;
  }

  /// Posts the web UI's review form to the real `TasksPage` route.
  Future<Response> review(String id, String form) => TasksPage().handler(
    Request(
      'POST',
      Uri.parse('http://localhost/tasks/$id/review'),
      headers: {'content-type': 'application/x-www-form-urlencoded'},
      body: form,
    ),
    context,
  );

  /// Runs `dartclaw feedback <args>` against the loopback API through a real client.
  Future<List<String>> cli(List<String> args) async {
    final output = <String>[];
    await (CommandRunner<void>('dartclaw', 'test')..addCommand(
          FeedbackListCommand(
            apiClient: DartclawApiClient(baseUri: server),
            writeLine: output.add,
          ),
        ))
        .run(args);
    return output;
  }

  Future<Object?> snapshot(String id) async => [
    await backend.query('SELECT status, version, config_json FROM tasks WHERE id = ?', [id]),
    (await events.listForTask(id)).map((event) => event.toJson()).toList(),
  ];
}

final _emptySidebar = (
  main: null,
  dmChannels: <SidebarSession>[],
  groupChannels: <SidebarSession>[],
  activeEntries: <SidebarSession>[],
  archivedEntries: <SidebarSession>[],
  activeTasks: <SidebarActiveTask>[],
  activeWorkflows: <SidebarActiveWorkflow>[],
  showChannels: true,
  tasksEnabled: false,
  activeSessionId: null,
);

final class _UnusedSessions implements SessionService {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}
