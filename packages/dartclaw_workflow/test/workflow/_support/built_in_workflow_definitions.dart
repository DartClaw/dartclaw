// Loaders and step helpers shared by the shipped workflow contract suites.
import 'dart:io';

import 'package:dartclaw_workflow/dartclaw_workflow.dart';

import 'workflow_test_paths.dart';

WorkflowDefinition loadBuiltInWorkflow(String fileName) {
  final yaml = File(shippedWorkflowPath(fileName)).readAsStringSync();
  return WorkflowDefinitionParser().parse(yaml);
}

/// All authored steps in a workflow. The parser already flattens foreach/loop
/// bodies into `def.steps`; nested steps live side-by-side with top-level ones
/// and are referenced from controllers via `foreachSteps` / `WorkflowLoop.steps`.
Iterable<WorkflowStep> flattenedSteps(WorkflowDefinition def) => def.steps;

/// Concatenates a step's prompt plus every `prompts[*]` entry. Used to match
/// against forbidden/required clauses without caring whether the step is
/// single- or multi-prompt.
String allPromptText(WorkflowStep step) {
  final buffer = StringBuffer();
  for (final p in step.prompts ?? const <String>[]) {
    buffer.writeln(p);
  }
  return buffer.toString();
}

String? effectiveDescription(OutputConfig? config) =>
    config == null ? null : PromptAugmenter.effectiveDescription(config);

/// The shipped definitions that review and remediate; propose-improvements reviews nothing.
const reviewingWorkflows = ['implement-plan.yaml', 'code-review.yaml'];
const shippedWorkflows = [...reviewingWorkflows, 'propose-improvements.yaml'];
