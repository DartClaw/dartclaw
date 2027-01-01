@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show ImprovementSignalsTool;
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';
import '../improvement/improvement_fixtures.dart';
import 'mcp_test_support.dart';

void main() {
  final readAt = afterStart(60);

  Future<void> withFixtures(Future<void> Function(ImprovementFixtures f, ImprovementSignalsTool tool) body) =>
      withPostgresBackend((backend, _) async {
        final f = ImprovementFixtures(backend);
        await body(f, ImprovementSignalsTool(signals: f.reader(), now: () => readAt));
      });

  McpCallerContext caller({String? sessionId, String? taskId}) =>
      McpCallerContext(authorityId: mcpStewardPrincipal, sourceEvent: 'test', sessionId: sessionId, taskId: taskId);

  Future<Map<String, dynamic>> answer(
    ImprovementSignalsTool tool,
    McpCallerContext context, [
    Map<String, dynamic> args = const {},
  ]) async {
    final result = await tool.callWithContext(args, context);
    return {
      'error': result is ToolResultError,
      ...jsonDecode(switch (result) {
        ToolResultText(:final content) => content,
        ToolResultError(:final message) => message,
      }) as Map<String, dynamic>,
    };
  }

  test("a step of run R gets acme's signals of the last 30 days, and nothing of another project", () async {
    await withFixtures((f, tool) async {
      await seedProjectSignals(f);

      final body = await answer(tool, caller(sessionId: 'session-r'));

      expect(body.keys, ['error', 'project', 'since', 'until', 'signals', 'truncated']);
      expect(
        (body['error'], body['project'], body['since'], body['until'], body['truncated']),
        (false, 'acme', readAt.subtract(const Duration(days: 30)).toIso8601String(), readAt.toIso8601String(), false),
      );
      final signals = (body['signals'] as List).cast<Map<String, dynamic>>();
      expect(signals, [
        {
          'kind': 'feedback',
          'run_id': 'task-a',
          'task_id': 'task-a',
          'resolution': 'push_back',
          'text': 'Read the skills first',
          'at': afterStart(1).toIso8601String(),
        },
        {
          'kind': 'feedback',
          'run_id': 'run-w',
          'step_id': 'plan-approval',
          'resolution': 'changes_requested',
          'text': 'Split the migration',
          'at': afterStart(2).toIso8601String(),
        },
        {'kind': 'run_failed', 'run_id': 'run-f', 'at': afterStart(10).toIso8601String()},
        {
          'kind': 'task_error',
          'run_id': 'run-w',
          'task_id': 'task-c',
          'step_id': 'implement',
          'at': afterStart(11).toIso8601String(),
        },
        {
          'kind': 'task_retry',
          'run_id': 'task-b',
          'task_id': 'task-b',
          'at': afterStart(12).add(const Duration(seconds: 1)).toIso8601String(),
        },
      ]);
      // The task id of the running step places the caller too.
      expect((await answer(tool, caller(taskId: 'step-r')))['project'], 'acme');
    });
  });

  test('no transcript, errors.md, error text or other resolver kind reaches the answer, and the tool '
      'takes no arguments', () async {
    final workspace = Directory.systemTemp.createTempSync('improvement_signals_workspace_');
    addTearDown(() => workspace.deleteSync(recursive: true));
    File(p.join(workspace.path, 'errors.md')).writeAsStringSync('ERRORS-MD-TEXT\n');
    await withFixtures((f, tool) async {
      await seedProjectSignals(f);

      final result = await tool.callWithContext(const {}, caller(sessionId: 'session-r'));
      final text = (result as ToolResultText).content;
      for (final leaked in leakedText) {
        expect(text, isNot(contains(leaked)), reason: leaked);
      }
      final signals = ((jsonDecode(text) as Map<String, dynamic>)['signals'] as List).cast<Map<String, dynamic>>();
      expect(signals.where((signal) => signal['kind'] != 'feedback').map((signal) => signal.containsKey('text')), [
        false,
        false,
        false,
      ]);

      final refused = await answer(tool, caller(sessionId: 'session-r'), {'resolver_kind': 'channel'});
      expect((refused['error'], refused['reason']), (true, 'invalid_request'));
      // Through dispatch the closed schema refuses the argument before the tool runs.
      final handler = McpProtocolHandler()..registerTool(tool);
      final dispatched = await callTool(
        handler.forCaller(
          McpCaller(
            identity: () => const McpCallerIdentity(authorityId: 'system', sessionId: 'session-r'),
          ),
        ),
        'improvement_signals',
        arguments: {'resolver_kind': 'channel'},
      );
      expect((dispatched['error'] as Map<String, dynamic>)['code'], -32602);
    });
  });

  test('SINCE and UNTIL set the window, and SINCE defaults to 30 days before it ends', () async {
    await withFixtures((f, tool) async {
      for (final (project, days) in [('acme', 1), ('acme', 29), ('acme', 31), ('acme', 45), ('beta', 2)]) {
        await f.row(
          'fb-$project-$days',
          taskId: 'task-$project-$days',
          project: project,
          at: readAt.subtract(Duration(days: days)),
        );
      }
      Future<(Object?, Object?, List<Object?>)> read(String id, Map<String, String> variables) async {
        await f.run(id, project: 'acme', status: WorkflowRunStatus.running, variables: variables);
        await f.task('step-$id', runId: id, status: TaskStatus.running);
        final body = await answer(tool, caller(taskId: 'step-$id'));
        return (
          body['since'],
          body['until'],
          [for (final signal in body['signals'] as List) (signal as Map)['run_id']],
        );
      }

      String daysAgo(int days) => readAt.subtract(Duration(days: days)).toIso8601String();

      final (since, until, runs) = await read('run-default', const {});
      expect((since, until), (daysAgo(30), daysAgo(0)));
      expect(runs, ['task-acme-29', 'task-acme-1']);

      final (_, _, wider) = await read('run-since', {'SINCE': daysAgo(60)});
      expect(wider, ['task-acme-45', 'task-acme-31', 'task-acme-29', 'task-acme-1']);

      final (shiftedSince, shiftedUntil, shifted) = await read('run-until', {'UNTIL': daysAgo(30)});
      expect((shiftedSince, shiftedUntil), (daysAgo(60), daysAgo(30)));
      expect(shifted, ['task-acme-45', 'task-acme-31']);

      final (_, _, both) = await read('run-both', {'SINCE': daysAgo(40), 'UNTIL': daysAgo(10)});
      expect(both, ['task-acme-31', 'task-acme-29']);
    });
  });

  test('a caller it cannot place is refused by code, and the tool stays listed', () async {
    await withFixtures((f, tool) async {
      await f.run('run-no-project', status: WorkflowRunStatus.running);
      await f.task('step-no-project', runId: 'run-no-project', status: TaskStatus.running, sessionId: 'session-np');
      await f.run(
        'run-bad-window',
        project: 'acme',
        status: WorkflowRunStatus.running,
        variables: {'SINCE': 'yesterday'},
      );
      await f.task('step-bad-window', runId: 'run-bad-window', status: TaskStatus.running, sessionId: 'session-bw');
      final handler = McpProtocolHandler()..registerTool(tool);
      final storeless = ImprovementSignalsTool(signals: null);

      for (final (label, refusing, context, code) in [
        ('chat turn', tool, caller(sessionId: 'chat-session'), 'not_a_workflow_step'),
        ('no step at all', tool, caller(), 'not_a_workflow_step'),
        ('no PROJECT', tool, caller(sessionId: 'session-np'), 'project_missing'),
        ('SINCE yesterday', tool, caller(sessionId: 'session-bw'), 'invalid_window'),
        ('no feedback store', storeless, caller(sessionId: 'session-bw'), 'improvement_not_enabled'),
      ]) {
        final body = await answer(refusing, context);
        expect((body['error'], body['reason']), (true, code), reason: label);
      }
      expect(handler.toolNames, ['improvement_signals']);
      expect(handler.toolAccess, {'improvement_signals': McpToolAccess.read});
      expect(tool.inputSchema, {
        'type': 'object',
        'properties': <String, Object?>{},
        'required': <String>[],
        'additionalProperties': false,
      });
    });
  });
}
