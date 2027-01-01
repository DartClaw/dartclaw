import 'package:dartclaw_runtime/src/task/tool_call_summary.dart';
import 'package:test/test.dart';

void main() {
  test('activity names what a Claude shell tool runs or watches', () {
    String activity(String tool, Map<String, dynamic> input) =>
        formatToolActivity(tool, context: summarizeToolInput(tool, input));

    expect(activity('PowerShell', {'description': 'list', 'command': 'Get-ChildItem'}), 'Running Get-ChildItem');
    expect(activity('Monitor', {'description': 'log', 'command': 'tail -f a.log'}), 'Monitoring tail -f a.log');
    expect(
      activity('Monitor', {
        'description': 'events',
        'ws': {'url': 'wss://example.com/s'},
      }),
      'Monitoring wss://example.com/s',
    );
  });
}
