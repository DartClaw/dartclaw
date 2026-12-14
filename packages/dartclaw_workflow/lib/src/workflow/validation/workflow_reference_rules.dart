part of '../workflow_definition_validator.dart';

extension _WorkflowReferenceRules on WorkflowDefinitionValidator {
  void _validateVariableReferences(WorkflowDefinition definition, List<WorkflowValidationError> errors) {
    final declaredVars = definition.variables.keys.toSet();
    if (definition.project != null) {
      final workflowProjectRefs = _engine.extractVariableReferences(definition.project!);
      for (final ref in workflowProjectRefs) {
        if (!declaredVars.contains(ref)) {
          errors.add(_refErr(null, 'Workflow project field references undeclared variable "{{$ref}}".'));
        }
      }
      _validateWorkflowSystemReferences(definition.project!, errors, location: 'Workflow project field');
    }

    for (final step in definition.steps) {
      // Extract variable references from all prompts combined (prompts optional for skill steps).
      final allPromptRefs = <String>{
        for (final p in step.prompts ?? const <String>[]) ..._engine.extractVariableReferences(p),
      };
      for (final prompt in step.prompts ?? const <String>[]) {
        _validateWorkflowSystemReferences(prompt, errors, stepId: step.id, location: 'Step "${step.id}" prompt');
      }
      _validateStepWorkflowSystemReferences(step, errors);
      for (final ref in allPromptRefs) {
        if (!declaredVars.contains(ref)) {
          errors.add(_refErr(step.id, 'Step "${step.id}" prompt references undeclared variable "{{$ref}}".'));
        }
      }
      for (final name in step.workflowVariables) {
        if (!declaredVars.contains(name)) {
          errors.add(
            _refErr(
              step.id,
              'Step "${step.id}" declares workflowVariables entry "$name" '
              'but the workflow has no top-level variable with that name.',
            ),
          );
        }
      }
    }
    final gitStrategy = definition.gitStrategy;
    if (gitStrategy != null) {
      _validateGitStrategyWorkflowSystemReferences(gitStrategy, errors);
    }
  }

  void _validateStepWorkflowSystemReferences(WorkflowStep step, List<WorkflowValidationError> errors) {
    final workdir = step.workdir;
    if (workdir != null) {
      _validateWorkflowSystemReferences(workdir, errors, stepId: step.id, location: 'Step "${step.id}" workdir');
    }
    final maxParallel = step.maxParallel;
    if (maxParallel is String) {
      _validateWorkflowSystemReferences(
        maxParallel,
        errors,
        stepId: step.id,
        location: 'Step "${step.id}" maxParallel',
      );
    }
  }

  void _validateGitStrategyWorkflowSystemReferences(
    WorkflowGitStrategy strategy,
    List<WorkflowValidationError> errors,
  ) {
    final artifacts = strategy.artifacts;
    if (artifacts != null) {
      final project = artifacts.project;
      if (project != null) {
        _validateWorkflowSystemReferences(project, errors, location: 'gitStrategy.artifacts.project');
      }
      final commitMessage = artifacts.commitMessage;
      if (commitMessage != null) {
        _validateWorkflowSystemReferences(commitMessage, errors, location: 'gitStrategy.artifacts.commitMessage');
      }
    }
  }

  void _validateWorkflowSystemReferences(
    String template,
    List<WorkflowValidationError> errors, {
    String? stepId,
    required String location,
  }) {
    for (final ref in _engine.extractWorkflowSystemReferences(template)) {
      if (_engine.isKnownWorkflowSystemVariable(ref)) continue;
      errors.add(
        _refErr(
          stepId,
          '$location references unknown workflow system variable "{{$ref}}". '
          'Known workflow system variables: ${_engine.knownWorkflowSystemVariablesDescription}.',
        ),
      );
    }
  }

  void _validateContextKeyConsistency(WorkflowDefinition definition, List<WorkflowValidationError> errors) {
    // Build set of step IDs that belong to each loop
    final stepToLoops = <String, Set<String>>{};
    for (final loop in definition.loops) {
      for (final stepId in loop.steps) {
        stepToLoops.putIfAbsent(stepId, () => {}).add(loop.id);
      }
    }

    // For each step, collect all context keys produced by preceding steps
    // and by steps in the same loop (for loop-aware validation).
    final producedSoFar = <String>{};
    for (var i = 0; i < definition.steps.length; i++) {
      final step = definition.steps[i];

      // Keys produced by all steps in the same loop(s) as this step
      final loopProduced = <String>{};
      final myLoops = stepToLoops[step.id] ?? {};
      if (myLoops.isNotEmpty) {
        for (final loop in definition.loops) {
          if (myLoops.contains(loop.id)) {
            for (final loopStepId in loop.steps) {
              final loopStep = definition.steps.firstWhere(
                (s) => s.id == loopStepId,
                orElse: () => step, // unreachable if loop references are valid
              );
              loopProduced.addAll(_readableContextKeys(loopStep));
            }
          }
        }
      }

      for (final input in step.inputs) {
        if (!producedSoFar.contains(input) && !loopProduced.contains(input)) {
          errors.add(
            _contextErr(
              step.id,
              'Step "${step.id}" reads context key "$input" but no preceding step declares it as an output.',
            ),
          );
        }
      }

      // Add this step's outputs to produced set for subsequent steps
      producedSoFar.addAll(_readableContextKeys(step));
    }
  }

  Iterable<String> _readableContextKeys(WorkflowStep step) => [
    ...step.outputKeys,
    if (step.taskType == WorkflowTaskType.bash) ...bashStepMetadataKeys(step.id),
  ];

  void _validateMapOverReferences(WorkflowDefinition definition, List<WorkflowValidationError> errors) {
    // Build the set of context keys produced by steps in order.
    // For each step with mapOver, verify the referenced key was produced by a prior step.
    final producedSoFar = <String>{};
    for (final step in definition.steps) {
      final mapOver = step.mapOver;
      if (mapOver != null) {
        if (!producedSoFar.contains(mapOver)) {
          errors.add(
            _contextErr(
              step.id,
              'Step "${step.id}" mapOver references "$mapOver" but no prior step '
              'declares it as a contextOutput.',
            ),
          );
        }
      }
      producedSoFar.addAll(step.outputKeys);
    }
  }

  WorkflowStep? _findStep(WorkflowDefinition definition, String stepId) {
    for (final step in definition.steps) {
      if (step.id == stepId) return step;
    }
    return null;
  }

  String? _resolveContinueTargetStepId(WorkflowDefinition definition, int stepIndex, WorkflowStep step) {
    final ref = step.continueSession;
    if (ref == null) return null;
    if (ref == '@previous') {
      return stepIndex > 0 ? definition.steps[stepIndex - 1].id : null;
    }
    return ref;
  }
}
