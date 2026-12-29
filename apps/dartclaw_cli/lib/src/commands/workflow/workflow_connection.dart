import 'package:args/args.dart';
import 'package:args/command_runner.dart' show UsageException;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show WriteLine, ExitFn;

typedef WorkflowConnectionContext = ({
  ArgResults? globalResults,
  DartclawConfig? config,
  WriteLine writeLine,
  WriteLine stderrLine,
  ExitFn exitFn,
  String prefix,
});

abstract interface class WorkflowConnection {
  Future<void> status(WorkflowConnectionContext context, String runId, void Function(Map<String, dynamic>) onResult);
  Future<void> runs(
    WorkflowConnectionContext context, {
    required String? status,
    required String? definition,
    required void Function(List<dynamic>) onResult,
  });
  Future<void> definition(
    WorkflowConnectionContext context,
    String name, {
    required String? projectId,
    required Map<String, String> variables,
    required bool resolved,
    required String? stepId,
    required void Function(Map<String, dynamic>) onResult,
  });
  Future<void> runAction(
    WorkflowConnectionContext context,
    String runId,
    String pathSuffix,
    void Function(Map<String, dynamic>) onResult, {
    String? executionSurfaceCandidate,
  });
  Future<void> cancel(
    WorkflowConnectionContext context,
    String runId,
    String? feedback,
    void Function(Map<String, dynamic>) onResult,
  );
  Future<void> run(
    WorkflowConnectionContext context, {
    required String workflowName,
    required Map<String, String> variables,
    required String? projectId,
    required WorkflowApprovalPolicy? approvals,
    required bool allowDirtyLocalPath,
    required bool inline,
    required bool jsonOutput,
    required Stream<void> Function() interrupts,
  });
}

/// The variables given as repeated `--var KEY=VALUE` arguments.
///
/// A malformed argument throws a [UsageException] carrying [usage].
Map<String, String> parseWorkflowVariables(List<String> args, {required String usage}) {
  final variables = <String, String>{};
  for (final arg in args) {
    final split = arg.indexOf('=');
    if (split < 1) {
      throw UsageException('Invalid variable format: "$arg" (expected KEY=VALUE)', usage);
    }
    variables[arg.substring(0, split)] = arg.substring(split + 1);
  }
  return variables;
}
