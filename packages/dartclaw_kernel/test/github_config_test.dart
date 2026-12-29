import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:test/test.dart';

void main() {
  group('GitHubWebhookConfig', () {
    setUp(DartclawConfig.clearExtensionParsers);
    tearDown(DartclawConfig.clearExtensionParsers);

    test('ensureGitHubWebhookConfigRegistered parses typed github config', () {
      ensureGitHubWebhookConfigRegistered();
      final config = DartclawConfig.load(
        fileReader: (path) {
          if (path == '/home/user/.dartclaw/dartclaw.yaml') {
            return '''
github:
  enabled: true
  webhook_secret: secret
  webhook_path: /hooks/github
  triggers:
    - event: pull_request
      actions: [opened]
      labels: [needs-review]
      workflow: code-review
''';
          }
          return null;
        },
        env: const {'HOME': '/home/user'},
      );

      final github = config.extension<GitHubWebhookConfig>('github');
      expect(github.enabled, isTrue);
      expect(github.webhookSecret, 'secret');
      expect(github.webhookPath, '/hooks/github');
      expect(github.triggers.single.actions, ['opened']);
      expect(github.triggers.single.labels, ['needs-review']);
      expect(github.triggers.single.workflow, 'code-review');
    });

    test('nothing supplies a trigger or a workflow the section leaves out', () {
      final warns = <String>[];
      expect(const GitHubWebhookConfig.defaults().triggers, isEmpty);
      expect(parseGitHubWebhookConfig({}, warns).triggers, isEmpty);
      expect(parseGitHubWebhookConfig({'triggers': <Object?>[]}, warns).triggers, isEmpty);

      final triggers = parseGitHubWebhookConfig({
        'triggers': [
          'code-review',
          {'event': 'pull_request'},
          {'workflow': '  '},
          {'workflow': 'review-pull-request'},
        ],
      }, warns).triggers;
      expect(triggers.map((trigger) => trigger.workflow), ['', '', '', 'review-pull-request']);
      expect(warns, isEmpty);
    });

    test('enabled github config warns when webhook_secret is missing', () {
      ensureGitHubWebhookConfigRegistered();
      final config = DartclawConfig.load(
        fileReader: (path) {
          if (path == '/home/user/.dartclaw/dartclaw.yaml') {
            return '''
github:
  enabled: true
''';
          }
          return null;
        },
        env: const {'HOME': '/home/user'},
      );

      expect(config.warnings, contains('github.webhook_secret is missing while github.enabled=true'));
      expect(config.reloadBlockingWarnings, contains('github.webhook_secret is missing while github.enabled=true'));
    });
  });
}
