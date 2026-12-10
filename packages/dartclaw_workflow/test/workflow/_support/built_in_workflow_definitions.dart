// Loaders and step helpers shared by the built-in workflow contract suites.
import 'dart:io';

import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:path/path.dart' as p;

import 'workflow_test_paths.dart';

WorkflowDefinition loadBuiltInWorkflow(String fileName) {
  final yaml = File(p.join(workflowDefinitionsDir(), fileName)).readAsStringSync();
  return WorkflowDefinitionParser().parse(yaml);
}

WorkflowDefinition loadInlineWorkflow(String fileName) {
  final dir = findAncestorDir(['.dartclaw/workflows/custom']);
  final yaml = File(p.join(dir, fileName)).readAsStringSync();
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

/// The built-ins that review and remediate; propose-improvements reviews nothing.
const reviewingWorkflows = ['implement-story.yaml', 'implement-prd.yaml', 'code-review.yaml'];
const builtInWorkflows = [...reviewingWorkflows, 'propose-improvements.yaml'];
const inlineWorkflows = ['implement-story-inline.yaml', 'implement-prd-inline.yaml'];
