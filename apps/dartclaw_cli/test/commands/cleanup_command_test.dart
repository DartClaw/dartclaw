import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/cleanup_command.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show formatByteSize;
import 'package:test/test.dart';

void main() {
  // The cleanup report and the scheduled-cleanup log line render every byte
  // figure through this one function; the server's page helper is a different
  // formatter and is deliberately not shared with it.
  test('byte figures render one tier per magnitude with one decimal above bytes', () {
    expect(formatByteSize(1023), '1023 B');
    expect(formatByteSize(1536), '1.5 KB');
    expect(formatByteSize(2 * 1024 * 1024), '2.0 MB');
    expect(formatByteSize(1610612736), '1.5 GB');
  });

  test('cleanup with both --dry-run and --enforce throws UsageException', () async {
    final runner = CommandRunner<void>('dartclaw', 'test')
      ..addCommand(CleanupCommand(config: const DartclawConfig(), exitFn: (code) => fail('Unexpected exit($code)')));
    await expectLater(runner.run(['cleanup', '--dry-run', '--enforce']), throwsA(isA<UsageException>()));
  });
}
