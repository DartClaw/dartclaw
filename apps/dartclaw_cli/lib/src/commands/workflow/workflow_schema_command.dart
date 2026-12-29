import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show renderWorkflowJsonSchema;

/// Prints the JSON Schema of the workflow language this binary accepts.
class WorkflowSchemaCommand extends Command<void> {
  final void Function(String) _write;

  new({void Function(String)? write}) : _write = write ?? stdout.write;

  @override
  String get name => 'schema';

  @override
  String get description => 'Print the workflow JSON Schema for this version (no server required)';

  @override
  void run() => _write(renderWorkflowJsonSchema());
}
