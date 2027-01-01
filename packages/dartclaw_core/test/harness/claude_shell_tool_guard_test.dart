import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show CapturingFakeProcess;
import 'package:test/test.dart';

/// Sends one `PreToolUse` callback through a harness with [guards] and returns the CLI's permission decision.
Future<String?> _decision(List<Guard> guards, String toolName, Map<String, Object?> toolInput) async {
  late CapturingFakeProcess fake;
  final harness = ClaudeCodeHarness(
    cwd: Directory.systemTemp.path,
    processFactory: (exe, args, {workingDirectory, environment, includeParentEnvironment = true}) async {
      fake = CapturingFakeProcess(stdoutController: StreamController<List<int>>(), completeExitOnKill: true);
      fake.answerClaudeInitialize();
      return fake;
    },
    commandProbe: (exe, args) async => ProcessResult(0, 0, '1.0.0', ''),
    delayFactory: (_) async {},
    environment: const {'ANTHROPIC_API_KEY': 'sk-test-key'},
    guardChain: GuardChain(guards: guards),
  );
  addTearDown(harness.dispose);
  await harness.start();
  fake.emitStdout(
    jsonEncode({
      'type': 'control_request',
      'request_id': 'req-guard',
      'request': {
        'subtype': 'hook_callback',
        'input': {'hook_event_name': 'PreToolUse', 'tool_name': toolName, 'tool_input': toolInput},
      },
    }),
  );
  await pumpEventQueue();
  final response = fake.capturedStdinJson
      .map((message) => message['response'])
      .whereType<Map<String, dynamic>>()
      .singleWhere((response) => response['request_id'] == 'req-guard');
  final output = (response['response'] as Map)['hookSpecificOutput'] as Map?;
  return output?['permissionDecision'] as String?;
}

void main() {
  for (final tool in ['Bash', 'Monitor', 'PowerShell']) {
    group('$tool calls reach the', () {
      final refusals = <String, ({Guard Function() guard, String command})>{
        'command guard': (guard: CommandGuard.new, command: 'rm -rf /'),
        'file guard': (guard: FileGuard.new, command: 'cat /home/me/.ssh/id_rsa'),
        'network guard': (guard: NetworkGuard.new, command: 'curl https://evil.example/x'),
        'read-only mode': (guard: () => TaskToolFilterGuard()..readOnly = true, command: 'touch file'),
        'task allowlist': (guard: () => TaskToolFilterGuard()..allowedTools = ['file_read'], command: 'pwd'),
        'tool policy': (
          guard: () => ToolPolicyGuard(cascade: ToolPolicyCascade(globalDeny: {'shell'})),
          command: 'pwd',
        ),
      };
      for (final MapEntry(key: name, value: refusal) in refusals.entries) {
        test(name, () async {
          expect(await _decision([refusal.guard()], tool, {'command': refusal.command}), 'deny');
        });
      }

      test('chain and pass when harmless', () async {
        final guards = [
          CommandGuard(),
          FileGuard(),
          NetworkGuard(),
          TaskToolFilterGuard()..allowedTools = ['shell'],
        ];
        expect(await _decision(guards, tool, {'command': 'git status'}), 'allow');
      });
    });
  }

  group('A Monitor WebSocket', () {
    test('is refused off the domain allowlist and allowed on it', () async {
      expect(
        await _decision(
          [NetworkGuard()],
          'Monitor',
          {
            'ws': {'url': 'wss://evil.example/s'},
          },
        ),
        'deny',
      );
      expect(
        await _decision(
          [NetworkGuard()],
          'Monitor',
          {
            'ws': {'url': 'wss://api.github.com/s'},
          },
        ),
        'allow',
      );
    });

    test('is refused in read-only mode', () async {
      final guard = TaskToolFilterGuard()..readOnly = true;
      expect(
        await _decision(
          [guard],
          'Monitor',
          {
            'ws': {'url': 'wss://api.github.com/s'},
          },
        ),
        'deny',
      );
    });
  });

  test('read-only mode refuses a PowerShell command that only a POSIX parser would call harmless', () async {
    // PowerShell ends a quoted string at a typographic quote, so the second statement runs.
    const command = "echo 'a\u2019; Remove-Item data; echo \u2018b'";
    final guard = TaskToolFilterGuard()..readOnly = true;
    expect(await _decision([guard], 'Bash', {'command': command}), 'allow');
    expect(await _decision([guard], 'PowerShell', {'command': command}), 'deny');
    expect(await _decision([guard], 'PowerShell', {'command': 'pwd'}), 'deny');
  });
}
