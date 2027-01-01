import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/api/config_apply_service.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tempDir;
  late String configPath;
  late String dataDir;
  late ConfigApplyService service;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('config_apply_service_test_');
    configPath = p.join(tempDir.path, 'dartclaw.yaml');
    dataDir = p.join(tempDir.path, 'data');
    Directory(dataDir).createSync();
    File(configPath).writeAsStringSync('''
governance:
  turn_limits:
    stall_timeout: 5m
    turn_timeout: 30m
''');
    service = ConfigApplyService(
      writer: ConfigWriter(configPath: configPath),
      validator: const ConfigValidator(),
      dataDir: dataDir,
    );
  });

  tearDown(() => tempDir.deleteSync(recursive: true));

  test('malformed and incoherent partial turn-limit writes are refused atomically', () async {
    for (final testCase in const [
      (updates: {'governance.turn_limits.turn_timeout': 'bogus'}, field: 'governance.turn_limits.turn_timeout'),
      (updates: {'governance.turn_limits.turn_timeout': '5m'}, field: 'governance.turn_limits.stall_timeout'),
    ]) {
      final before = File(configPath).readAsStringSync();

      final result = await service.apply(testCase.updates);

      expect(result.errors, hasLength(1));
      expect(result.errors.single.field, testCase.field);
      expect(result.applied, isEmpty);
      expect(result.pendingRestart, isEmpty);
      expect(File(configPath).readAsStringSync(), before);
      expect(File(p.join(dataDir, 'restart.pending')).existsSync(), isFalse);
    }
  });

  test('a change outside channels.slack that Slack could not start with is refused', () async {
    const slackConfig = '''
credentials:
  slack-bot: {api_key: xoxb-private-bot-value}
  slack-app: {api_key: xapp-private-app-value}
knowledge:
  inbox:
    enabled: true
channels:
  slack:
    enabled: true
    webhook_path: /integrations/slack
    bot_token_credential: slack-bot
    app_token_credential: slack-app
    dm_access: pairing
    history_feed:
      enabled: true
      channels: [{id: C0ENG}]
''';
    for (final (updates, problem) in const [
      ({'knowledge.inbox.enabled': false}, 'requires knowledge.inbox.enabled'),
      ({'channels.google_chat.webhook_path': '/integrations/slack'}, 'collides with the Google Chat webhook path'),
    ]) {
      File(configPath).writeAsStringSync(slackConfig);

      final result = await service.apply(updates);

      expect(result.errors.single.message, contains(problem));
      expect(result.errors.single.field, updates.keys.single);
      expect(File(configPath).readAsStringSync(), slackConfig);
    }
  });
}
