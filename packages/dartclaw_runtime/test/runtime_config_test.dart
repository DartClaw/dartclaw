import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:test/test.dart';

void main() {
  group('RuntimeConfig', () {
    test('gitSyncPushEnabled defaults to true', () {
      final rc = RuntimeConfig(heartbeatEnabled: false, gitSyncEnabled: false);
      expect(rc.gitSyncPushEnabled, isTrue);
    });
  });
}
