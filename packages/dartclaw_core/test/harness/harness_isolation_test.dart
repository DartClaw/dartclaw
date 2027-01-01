import 'package:dartclaw_core/dartclaw_core.dart' show HarnessLaunchOptions;
import 'package:test/test.dart';

import 'harness_test_support.dart';

void main() {
  group('harness startup isolation (--setting-sources)', () {
    test('default non-containerized spawn omits --setting-sources project', () async {
      final capturedArgs = await startHarnessAndCaptureArgs();

      expect(capturedArgs, isNot(contains('--setting-sources')));
      expect(capturedArgs, isNot(contains('project')));
    });

    test('inherit_user_settings false passes --setting-sources project before --model', () async {
      final capturedArgs = await startHarnessAndCaptureArgs(
        providerOptions: const {'inherit_user_settings': false},
        harnessConfig: const HarnessLaunchOptions(model: 'opus'),
      );

      final settingIdx = capturedArgs.indexOf('--setting-sources');
      final modelIdx = capturedArgs.indexOf('--model');
      expect(settingIdx, isNot(-1));
      expect(modelIdx, isNot(-1));
      expect(settingIdx, lessThan(modelIdx));
      expect(capturedArgs[settingIdx + 1], 'project');
    });

    test('names a model only when one is configured, so Claude Code picks its own default', () async {
      expect(await startHarnessAndCaptureArgs(), isNot(contains('--model')));
      expect(
        await startHarnessAndCaptureArgs(harnessConfig: const HarnessLaunchOptions(model: 'sonnet')),
        containsAllInOrder(['--model', 'sonnet']),
      );
    });

    test('--print and --output-format stream-json are also present (baseline)', () async {
      final capturedArgs = await startHarnessAndCaptureArgs();

      expect(capturedArgs, contains('--print'));
      expect(capturedArgs, contains('--output-format'));
      expect(capturedArgs, contains('stream-json'));
    });
  });
}
