import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_schema_command.dart';
import 'package:test/test.dart';

void main() {
  test('workflow schema prints the published workflow schema', () async {
    final library = (await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_cli/src/runner.dart')))!;
    final published = File.fromUri(library.resolve('../../../../schemas/workflow.schema.json')).readAsBytesSync();
    final output = StringBuffer();
    final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(WorkflowSchemaCommand(write: output.write));
    exitCode = 0;

    await runner.run(['schema']);

    expect(utf8.encode(output.toString()), published);
    expect(exitCode, 0);
  });
}
