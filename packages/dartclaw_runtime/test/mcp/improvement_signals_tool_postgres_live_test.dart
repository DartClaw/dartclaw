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
  final readAt = afterT(60);

  Future<void> withFixtures(Future<void> Function(ImprovementFixtures f, ImprovementSignalsTool tool) body) =>
      withPostgresBackend((backend, _) async {
        await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
        final f = ImprovementFixtures(backend);
        await body(f, ImprovementSignalsTool(signals: f.reader(), proposals: f.proposals, now: () => readAt));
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

  test("scenario S01: a step of run R gets acme's five signals, the held-back pattern and the open proposal, and "
      'the host records what R was supplied', () async {
    await withFixtures((f, tool) async {
      await seedScenarioS01(f);

      final body = await answer(tool, caller(sessionId: 'session-r'));

      expect(body.keys, ['error', 'project', 'since', 'until', 'signals', 'held_back', 'open_proposals', 'truncated']);
      expect(
        (body['error'], body['project'], body['since'], body['until'], body['truncated']),
        (false, 'acme', watermarkT.toIso8601String(), readAt.toIso8601String(), false),
      );
      final signals = (body['signals'] as List).cast<Map<String, dynamic>>();
      expect(signals, [
        {
          'id': 'feedback:fb-push-back',
          'kind': 'feedback',
          'run': {'id': 'task-a', 'kind': 'task'},
          'task_id': 'task-a',
          'resolution': 'push_back',
          'text': 'Read the skills first',
          'at': afterT(1).toIso8601String(),
        },
        {
          'id': 'feedback:fb-gate',
          'kind': 'feedback',
          'run': {'id': 'run-w', 'kind': 'workflow'},
          'step_id': 'plan-approval',
          'resolution': 'changes_requested',
          'text': 'Split the migration',
          'at': afterT(2).toIso8601String(),
        },
        {
          'id': 'run_failed:run-f',
          'kind': 'run_failed',
          'run': {'id': 'run-f', 'kind': 'workflow'},
          'at': afterT(10).toIso8601String(),
        },
        {
          'id': 'task_error:event-c-error',
          'kind': 'task_error',
          'run': {'id': 'run-w', 'kind': 'workflow'},
          'task_id': 'task-c',
          'step_id': 'implement',
          'at': afterT(11).toIso8601String(),
        },
        {
          'id': 'task_retry:event-b-retry',
          'kind': 'task_retry',
          'run': {'id': 'task-b', 'kind': 'task'},
          'task_id': 'task-b',
          'at': afterT(12).add(const Duration(seconds: 1)).toIso8601String(),
        },
      ]);
      expect(body['held_back'], [
        {
          'pattern': 'skills not read first',
          'target': {'kind': 'project_file', 'value': '.agents/skills/impl/SKILL.md'},
          'problem': 'Edits start before the skills are read.',
          'citing_runs': [
            {'id': 'task-old-1', 'kind': 'task'},
            {'id': 'task-old-2', 'kind': 'task'},
          ],
        },
      ]);
      expect(body['open_proposals'], [
        {
          'id': 'proposal-open',
          'pattern': 'missing migration test',
          'target': {'kind': 'andthen_skill', 'value': 'andthen:plan'},
        },
      ]);

      final supply = (await f.proposals.supplyFor('run-r'))!;
      expect((supply.projectId, supply.readUntil, supply.readAt, supply.completedAt), ('acme', readAt, readAt, null));
      expect(supply.runs.keys, unorderedEquals(['task-a', 'run-w', 'run-f', 'task-b']));
      expect(
        {for (final run in supply.runs.values) run.id: run.kind.name},
        {'task-a': 'task', 'run-w': 'workflow', 'run-f': 'workflow', 'task-b': 'task'},
      );
      expect(supply.aliases, {'task-c': 'run-w'});
      // The task id of the running step places the caller too.
      expect((await answer(tool, caller(taskId: 'step-r')))['project'], 'acme');
    });
  });

  test('scenario S02: no transcript, errors.md, error text or other resolver kind reaches the answer, and the tool '
      'takes no arguments', () async {
    final workspace = Directory.systemTemp.createTempSync('improvement_signals_workspace_');
    addTearDown(() => workspace.deleteSync(recursive: true));
    File(p.join(workspace.path, 'errors.md')).writeAsStringSync('ERRORS-MD-TEXT\n');
    await withFixtures((f, tool) async {
      await seedScenarioS01(f);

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
      expect(signals.map((signal) => signal['id']), isNot(contains(startsWith('feedback:fb-channel'))));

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

  test('scenario S03: with no completed run the window starts at the oldest signal and stops at 500; SINCE and '
      'UNTIL override the watermark', () async {
    await withFixtures((f, tool) async {
      await f.run('run-r', project: 'acme', status: WorkflowRunStatus.running);
      await f.task('step-r', runId: 'run-r', status: TaskStatus.running, sessionId: 'session-r');
      final base = DateTime.utc(2026, 1, 1);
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
              createdAt: base.add(Duration(minutes: i)),
            ),
          );
        }
      });

      final first = await answer(tool, caller(sessionId: 'session-r'));
      final signals = (first['signals'] as List).cast<Map<String, dynamic>>();
      expect((first['since'], first['truncated'], signals.length), (null, true, 500));
      expect(signals.first['id'], 'feedback:fb-000');
      final lastSupplied = base.add(const Duration(minutes: 499));
      expect(first['until'], lastSupplied.toIso8601String());
      expect((await f.proposals.supplyFor('run-r'))!.readUntil, lastSupplied);

      await f.run(
        'run-window',
        project: 'acme',
        status: WorkflowRunStatus.running,
        variables: {
          'SINCE': base.add(const Duration(minutes: 99)).toIso8601String(),
          'UNTIL': base.add(const Duration(minutes: 110)).toIso8601String(),
        },
      );
      await f.task('step-window', runId: 'run-window', status: TaskStatus.running, sessionId: 'session-window');
      await f.completedSupply('run-previous', 'acme', base.add(const Duration(minutes: 550)));

      // An UNTIL after the read time ends at the read time: nothing later has been read, so the watermark must not
      // pass it.
      await f.run(
        'run-future',
        project: 'acme',
        status: WorkflowRunStatus.running,
        variables: {'UNTIL': readAt.add(const Duration(days: 1)).toIso8601String()},
      );
      await f.task('step-future', runId: 'run-future', status: TaskStatus.running, sessionId: 'session-future');
      final future = await answer(tool, caller(sessionId: 'session-future'));
      expect(future['until'], readAt.toIso8601String());
      expect((await f.proposals.supplyFor('run-future'))!.readUntil, readAt);

      final window = await answer(tool, caller(sessionId: 'session-window'));
      expect(((window['signals'] as List).cast<Map<String, dynamic>>().map((signal) => signal['id'])), [
        for (var i = 100; i <= 110; i++) 'feedback:fb-$i',
      ]);
      expect(
        (window['since'], window['until'], window['truncated']),
        (
          base.add(const Duration(minutes: 99)).toIso8601String(),
          base.add(const Duration(minutes: 110)).toIso8601String(),
          false,
        ),
      );
    });
  });

  test(
    'scenario S04: a caller it cannot place is refused by code, no supply is recorded, and the tool stays listed',
    () async {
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
        final storeless = ImprovementSignalsTool(signals: null, proposals: null);

        for (final (label, refusing, context, code) in [
          ('chat turn', tool, caller(sessionId: 'chat-session'), 'not_a_workflow_step'),
          ('no step at all', tool, caller(), 'not_a_workflow_step'),
          ('no PROJECT', tool, caller(sessionId: 'session-np'), 'project_missing'),
          ('SINCE yesterday', tool, caller(sessionId: 'session-bw'), 'invalid_window'),
          ('no proposal store', storeless, caller(sessionId: 'session-bw'), 'improvement_not_enabled'),
        ]) {
          final body = await answer(refusing, context);
          expect((body['error'], body['reason']), (true, code), reason: label);
        }
        for (final runId in ['run-no-project', 'run-bad-window']) {
          expect(await f.proposals.supplyFor(runId), isNull, reason: runId);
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
    },
  );
}
