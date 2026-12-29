import 'dart:async';
import 'dart:convert';

import 'package:dartclaw_core/src/harness/claude_code_harness.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show CapturingFakeProcess;
import 'package:test/test.dart';

import 'harness_test_support.dart';

Future<(ClaudeCodeHarness, CapturingFakeProcess)> _startHarness({
  GuardChain? guardChain,
  GuardAuditLogger? auditLogger,
  void Function(String, String?)? onPermissionDenied,
}) async {
  final process = makeCapturingClaudeProcess();
  final harness = buildClaudeHarness(
    guardChain: guardChain,
    processFactory: capturingInitFactory(process: process),
    auditLogger: auditLogger,
    onPermissionDenied: onPermissionDenied,
  );
  addTearDown(harness.dispose);
  await harness.start();
  return (harness, process);
}

void _emitHook(CapturingFakeProcess process, String requestId, Map<String, dynamic> input) {
  process.emitStdout(
    jsonEncode({
      'type': 'control_request',
      'request_id': requestId,
      'request': {'subtype': 'hook_callback', 'input': input},
    }),
  );
}

Iterable<Map<String, dynamic>> _responses(CapturingFakeProcess process, String requestId) =>
    process.capturedStdinJson.where((message) => (message['response'] as Map?)?['request_id'] == requestId);

void main() {
  test('a guard that finishes after its Claude turn cannot grant access', () async {
    final guard = _DelayedGuard();
    final (h, process) = await _startHarness(guardChain: GuardChain(guards: [guard]));
    final turn = h.turn(
      sessionId: 'owner',
      messages: const [
        {'role': 'user', 'content': 'read'},
      ],
      systemPrompt: '',
    );
    await pumpEventQueue();
    _emitHook(process, 'late', {'hook_event_name': 'PreToolUse', 'tool_name': 'Read', 'tool_input': {}});
    await guard.entered.future;
    process.emitStdout(jsonEncode({'type': 'result', 'result': 'done'}));
    await turn;
    guard.decision.complete(GuardVerdict.pass());
    await pumpEventQueue();
    final response = _responses(process, 'late').single['response']['response'];
    expect(response['hookSpecificOutput']['permissionDecision'], 'deny');
  });

  test('PermissionDenied observer failure still acknowledges this and the next callback exactly once', () async {
    final (_, process) = await _startHarness(onPermissionDenied: (_, _) => throw StateError('observer failed'));

    _emitHook(process, 'permission-fail', {'hook_event_name': 'PermissionDenied', 'tool_name': 'Bash'});
    _emitHook(process, 'permission-next', {'hook_event_name': 'PermissionDenied', 'tool_name': 'Read'});
    await pumpEventQueue();

    expect(_responses(process, 'permission-fail'), hasLength(1));
    expect(_responses(process, 'permission-next'), hasLength(1));
  });

  test('PostToolUse audit failure still acknowledges this and the next callback exactly once', () async {
    final (_, process) = await _startHarness(auditLogger: _ThrowingPostToolUseAuditLogger());

    _emitHook(process, 'post-fail', {
      'hook_event_name': 'PostToolUse',
      'tool_name': 'Bash',
      'tool_response': {'result': 'ok'},
    });
    _emitHook(process, 'post-next', {
      'hook_event_name': 'PostToolUse',
      'tool_name': 'Read',
      'tool_response': {'result': 'ok'},
    });
    await pumpEventQueue();

    expect(_responses(process, 'post-fail'), hasLength(1));
    expect(_responses(process, 'post-next'), hasLength(1));
  });
}

final class _DelayedGuard extends RecordingGuard {
  final entered = Completer<void>();
  final decision = Completer<GuardVerdict>();

  @override
  Future<GuardVerdict> evaluate(GuardContext context) {
    entered.complete();
    return decision.future;
  }
}

final class _ThrowingPostToolUseAuditLogger extends GuardAuditLogger {
  @override
  void logPostToolUse({required String toolName, required bool success, required Map<String, dynamic> response}) {
    throw StateError('audit failed');
  }
}
