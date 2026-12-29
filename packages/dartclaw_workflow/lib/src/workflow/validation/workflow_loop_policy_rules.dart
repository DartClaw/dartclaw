part of '../workflow_definition_validator.dart';

extension _WorkflowLoopPolicyRules on WorkflowDefinitionValidator {
  /// Validates each loop's `onMaxIterations` policy.
  ///
  /// `continue` and `fail-and-push` are top-level loop policies; `escalate` is
  /// the foreach-nested counterpart of `continue` for remediation loops that
  /// should pause for review.
  void _validateLoopMaxIterationsPolicy(WorkflowDefinition definition, List<WorkflowValidationError> errors) {
    const allowed = WorkflowDslRules.loopMaxIterationsPolicies;
    final foreachNestedLoopIds = <String>{
      for (final step in definition.steps)
        if (step.foreachSteps != null) ...step.foreachSteps!,
    };

    for (final loop in definition.loops) {
      if (!allowed.contains(loop.onMaxIterations)) {
        errors.add(
          _err(
            WorkflowValidationErrorType.invalidLoopPolicy,
            'Loop "${loop.id}" has invalid onMaxIterations "${loop.onMaxIterations}" '
            '(must be "${WorkflowLoop.onMaxIterationsFail}", "${WorkflowLoop.onMaxIterationsContinue}", '
            '"${WorkflowLoop.onMaxIterationsEscalate}", or "${WorkflowLoop.onMaxIterationsFailAndPush}").',
            loopId: loop.id,
          ),
        );
        continue;
      }

      if (loop.onMaxIterations == WorkflowLoop.onMaxIterationsContinue && foreachNestedLoopIds.contains(loop.id)) {
        errors.add(
          _err(
            WorkflowValidationErrorType.invalidLoopPolicy,
            'Loop "${loop.id}" is nested under a foreach body and cannot use '
            'onMaxIterations "${WorkflowLoop.onMaxIterationsContinue}"; nested loops must keep '
            'fail-on-exhaustion or opt into "${WorkflowLoop.onMaxIterationsEscalate}".',
            loopId: loop.id,
          ),
        );
      }

      if (loop.onMaxIterations == WorkflowLoop.onMaxIterationsFailAndPush && foreachNestedLoopIds.contains(loop.id)) {
        errors.add(
          _err(
            WorkflowValidationErrorType.invalidLoopPolicy,
            'Loop "${loop.id}" is nested under a foreach body and cannot use '
            'onMaxIterations "${WorkflowLoop.onMaxIterationsFailAndPush}"; fail-and-push applies to '
            'top-level loops only.',
            loopId: loop.id,
          ),
        );
      }

      if (loop.onMaxIterations == WorkflowLoop.onMaxIterationsEscalate && !foreachNestedLoopIds.contains(loop.id)) {
        errors.add(
          _err(
            WorkflowValidationErrorType.invalidLoopPolicy,
            'Loop "${loop.id}" is not nested under a foreach body and cannot use '
            'onMaxIterations "${WorkflowLoop.onMaxIterationsEscalate}"; top-level loops must use '
            '"${WorkflowLoop.onMaxIterationsContinue}" for max-iteration fall-through.',
            loopId: loop.id,
          ),
        );
      }
    }
  }
}
