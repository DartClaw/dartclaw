import 'package:dartclaw_core/src/harness/codex_settings.dart';
import 'package:test/test.dart';

void main() {
  group('CodexSettings', () {
    test('translateSandbox maps documented YAML values to Codex values', () {
      expect(CodexSettings.translateSandbox('read-only'), 'readOnly');
      expect(CodexSettings.translateSandbox('workspace-write'), 'workspaceWrite');
      expect(CodexSettings.translateSandbox('danger-full-access'), 'dangerFullAccess');
      expect(CodexSettings.translateSandbox(' workspace-write '), 'workspaceWrite');
      expect(CodexSettings.translateSandbox(null), isNull);
      expect(CodexSettings.translateSandbox('   '), isNull);
      expect(CodexSettings.translateSandbox('unknown-value'), isNull);
    });

    test('translateApproval maps documented YAML values to Codex values', () {
      expect(CodexSettings.translateApproval('on-request'), 'on-request');
      // Codex rejects a category's requests itself when its flag is false, so each must reach the host.
      expect(CodexSettings.translateApproval('unless-allow-listed'), {
        'granular': {
          'mcp_elicitations': true,
          'request_permissions': true,
          'rules': true,
          'sandbox_approval': true,
          'skill_approval': true,
        },
      });
      expect(CodexSettings.translateApproval('never'), 'never');
      expect(CodexSettings.translateApproval(' on-request '), 'on-request');
      expect(CodexSettings.translateApproval(null), isNull);
      expect(CodexSettings.translateApproval('   '), isNull);
      expect(CodexSettings.translateApproval('unknown-value'), isNull);
    });

    test('buildDynamicSettings includes only non-null fields', () {
      expect(CodexSettings.buildDynamicSettings(model: 'gpt-5', effort: ' high ', cwd: '/tmp/workspace'), {
        'model': 'gpt-5',
        'effort': 'high',
        'cwd': '/tmp/workspace',
      });
    });

    test('buildDynamicSettings applies sandbox and approval translation', () {
      expect(
        CodexSettings.buildDynamicSettings(
          model: 'gpt-5',
          cwd: '/tmp/workspace',
          sandbox: 'workspace-write',
          approval: 'on-request',
        ),
        {'model': 'gpt-5', 'cwd': '/tmp/workspace', 'sandbox': 'workspaceWrite', 'approval_policy': 'on-request'},
      );
    });

    test('buildDynamicSettings keeps extra roots exclusive to workspace-write', () {
      expect(CodexSettings.buildDynamicSettings(sandbox: 'workspace-write', writableRoots: const ['/agents/a']), {
        'sandbox': 'workspaceWrite',
        'writable_roots': ['/agents/a'],
      });
      expect(CodexSettings.buildDynamicSettings(sandbox: 'read-only', writableRoots: const ['/agents/a']), {
        'sandbox': 'readOnly',
      });
    });

    test('buildDynamicSettings filters blank and unknown values', () {
      expect(
        CodexSettings.buildDynamicSettings(model: '  ', cwd: '\t', sandbox: 'unknown-value', approval: 'not-real'),
        isEmpty,
      );
    });
  });
}
