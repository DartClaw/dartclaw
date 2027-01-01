import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DatabaseBackend;
import 'package:dartclaw_testing/dartclaw_testing.dart' show CapturingFakeProcess, TestPostgresInstallation;
import 'package:shelf/shelf.dart' show Response;
import 'package:test/test.dart' show addTearDown;

import 'team_conversations_fixture.dart';

extension OperationsServe on TeamServe {
  Future<Response> send(String sid, String input, {String? submission, String? attachment}) => call(
    'POST',
    '/api/sessions/$sid/send',
    body: {
      'message': input,
      'submission_id': submission ?? input,
      'revision_id': 'rev-${submission ?? input}',
      if (attachment != null)
        'attachments': jsonEncode([
          {'id': attachment},
        ]),
    },
  );

  /// Stores settled tool calls of 2 KiB output under the oldest attempt.
  Future<void> retainEarlierRecords(String sid, int count) async {
    var state = await runtime.sessionService.getConversationState(sid);
    final owner = state.submissions.first;
    for (var i = 0; i < count; i++) {
      state = state.putRecord(
        ConversationDisplayRecord(
          id: 'earlier$i',
          attemptId: owner.attemptId!,
          turnId: owner.turnId!,
          kind: ConversationRecordKind.tool,
          state: ConversationRecordState.succeeded,
          label: 'Bash',
          result: '$i '.padRight(2048, 'x'),
          createdAt: owner.createdAt,
          updatedAt: owner.updatedAt,
        ),
      );
    }
    await runtime.sessionService.updateConversationState(sid, state);
  }

  Future<void> completeToolsAndApproval(
    CapturingFakeProcess process,
    String sid,
    String submission,
    PostgresBackend observer,
  ) async {
    final (first, second, approval) = ('$submission-first', '$submission-second', '$submission-approval');
    process
      ..useTool(first, input: {'command': 'ls'})
      ..finishTool(first, 'listed')
      ..useTool(second, input: {'command': 'pwd'})
      ..finishTool(second, 'printed')
      ..requestApproval(approval);
    await observer.awaitRecords(sid, {first: 'succeeded', second: 'succeeded', approval: 'pending'});
    final turn =
        (await observer.query(
              "SELECT claim::jsonb->>'turnId' AS turn FROM conversation_work WHERE session_id=? AND submission_id=?",
              [sid, submission],
            )).single['turn']!
            as String;
    await runtime.server!.turns.resolveToolApproval(sessionId: sid, turnId: turn, requestId: approval, approved: true);
    await observer.awaitRecords(sid, {approval: 'approved'});
  }

  Future<ConversationState> idle(String sid) => awaitTeamState(() async {
    final state = await runtime.sessionService.getConversationState(sid);
    return state.submissions.every((s) => s.workState == ConversationWorkState.completed) ? state : null;
  }, 'settled conversation');
}

extension OperationsProvider on CapturingFakeProcess {
  void _emit(Map<String, Object?> frame) => emitStdout(jsonEncode(frame));

  void useTool(String id, {required Map<String, Object?> input}) => _emit({
    'type': 'assistant',
    'message': {
      'content': [
        {'type': 'tool_use', 'id': id, 'name': 'Bash', 'input': input},
      ],
    },
  });

  void finishTool(String id, String output) => _emit({
    'type': 'user',
    'message': {
      'content': [
        {'type': 'tool_result', 'tool_use_id': id, 'content': output},
      ],
    },
  });

  void requestApproval(String id) => _emit({
    'type': 'control_request',
    'request_id': id,
    'request': {
      'subtype': 'can_use_tool',
      'tool_name': 'Bash',
      'tool_use_id': '$id-tool',
      'input': {'command': 'git push'},
    },
  });
}

extension OperationsObserver on DatabaseBackend {
  /// Reads committed rows outside the measured connection until each display record has the expected state.
  Future<void> awaitRecords(String sid, Map<String, String> expected) => awaitTeamState<bool>(() async {
    final rows = await query('SELECT id,state FROM conversation_records WHERE session_id=?', [sid]);
    final states = {for (final row in rows) row['id']: row['state']};
    return expected.entries.every((entry) => states[entry.key] == entry.value) ? true : null;
  }, 'display records $expected');
}

extension OperationsInstallation on TestPostgresInstallation {
  Future<TeamServe> launch({bool initialize = true}) async {
    final backend = await open(initialize: initialize);
    final app = TeamServe(root);
    addTearDown(app.close);
    await app.restart(dreaming: false, backend: backend);
    return app;
  }
}
