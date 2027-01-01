@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/src/harness/codex_settings.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show ClaudeProviderOptions;
import 'package:test/test.dart';

void main() {
  test('the real Codex app-server parses every approval value DartClaw sends', () async {
    final home = Directory.systemTemp.createTempSync('codex_approval_policy_cli_');
    addTearDown(() => home.deleteSync(recursive: true));
    final process = await Process.start(
      'codex',
      ['app-server'],
      workingDirectory: home.path,
      environment: {'CODEX_HOME': home.path},
    );
    addTearDown(process.kill);
    process.stderr.drain<void>().ignore();
    final responses = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .map((line) => jsonDecode(line) as Map<String, dynamic>)
        .where((message) => message['id'] != null)
        .asBroadcastStream();
    var id = 0;
    Future<Map<String, dynamic>> request(String method, Map<String, dynamic> params) {
      final requestId = ++id;
      final response = responses.firstWhere((message) => message['id'] == requestId);
      process.stdin.writeln(jsonEncode({'id': requestId, 'method': method, 'params': params}));
      return response.timeout(const Duration(seconds: 20));
    }

    await request('initialize', {
      'clientInfo': {'name': 'dartclaw', 'version': '0'},
      ...CodexSettings.initializeCapabilities('unless-allow-listed'),
    });
    process.stdin.writeln(jsonEncode({'method': 'initialized'}));

    for (final approval in ClaudeProviderOptions.approvalValues) {
      // Codex parses the request before it looks the thread up, so no model turn can start.
      final response = await request('turn/start', {
        'threadId': '00000000-0000-7000-8000-000000000000',
        'input': [
          {'type': 'text', 'text': 'unused'},
        ],
        'approvalPolicy': CodexSettings.translateApproval(approval),
      });
      expect((response['error'] as Map?)?['message'], startsWith('thread not found'), reason: approval);
    }
  });
}
