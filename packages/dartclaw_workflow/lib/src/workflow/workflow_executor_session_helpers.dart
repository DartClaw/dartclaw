part of 'workflow_executor.dart';

extension WorkflowExecutorSessionHelpers on WorkflowExecutor {
  // ── Project ID resolution ───────────────────────────────────────────────────

  String? _resolveProjectId(
    WorkflowDefinition definition,
    WorkflowStep step,
    WorkflowContext context, {
    required ResolvedStepConfig resolved,
    Map<String, OutputConfig>? effectiveOutputs,
  }) {
    if (!_shouldBindWorkflowProject(definition, step, resolved, effectiveOutputs: effectiveOutputs)) {
      return null;
    }
    return _resolveWorkflowProjectTemplate(definition.project, context);
  }

  String? _resolveProjectIdWithMap(
    WorkflowDefinition definition,
    WorkflowStep step,
    WorkflowContext context,
    MapContext mapContext, {
    required ResolvedStepConfig resolved,
    Map<String, OutputConfig>? effectiveOutputs,
  }) {
    if (!_shouldBindWorkflowProject(definition, step, resolved, effectiveOutputs: effectiveOutputs)) {
      return null;
    }
    return _resolveWorkflowProjectTemplateWithMap(definition.project, context, mapContext);
  }

  String? _resolveWorkflowProjectTemplate(String? template, WorkflowContext context) {
    if (template == null) return null;
    final String resolved;
    try {
      resolved = _templateEngine.resolve(template, context).trim();
    } on ArgumentError {
      // An optional, unset project variable (e.g. `{{PROJECT}}` in standalone/
      // inline runs with no registered project) means "no bound project", not a
      // run failure. Required variables are enforced at start; only optional
      // ones reach here unresolved.
      return null;
    }
    return resolved.isEmpty ? null : resolved;
  }

  String? _resolveWorkflowProjectTemplateWithMap(String? template, WorkflowContext context, MapContext mapContext) {
    if (template == null) return null;
    final String resolved;
    try {
      resolved = _templateEngine.resolveWithMap(template, context, mapContext).trim();
    } on ArgumentError {
      return null;
    }
    return resolved.isEmpty ? null : resolved;
  }

  // ── Session continuity ──────────────────────────────────────────────────────

  /// Warns when a continued session overrides the provider [step] is configured
  /// with: a step cannot resume a session of another provider family. The
  /// step's own model is kept regardless; a role's only on the root's provider.
  void _warnOnContinuedProviderMismatch(WorkflowStep step, EffectiveStepConfig effective) {
    final stepProvider = effective.settings.provider;
    final StepValue(value: rootProvider, fromStep: rootStepId) = effective.provider;
    if (stepProvider == null || rootProvider == null || rootStepId == null) return;
    final rootFamily = ProviderIdentity.family(rootProvider);
    final stepFamily = ProviderIdentity.family(stepProvider);
    if (rootFamily == stepFamily) return;
    WorkflowExecutor._log.warning(
      'Step "${step.id}" uses continueSession but its resolved provider "$stepProvider" '
      '(family: $stepFamily) differs from root step "$rootStepId" provider "$rootProvider" '
      '(family: $rootFamily). Falling back to root provider "$rootProvider" for session continuity.',
    );
  }

  String? _resolveContinueSessionRootProviderSessionId(
    WorkflowDefinition definition,
    WorkflowStep step,
    WorkflowContext context,
  ) {
    final rootStep = continuedSessionRootStep(definition, step);
    if (rootStep == null) return null;
    final raw = context['${rootStep.id}.providerSessionId'];
    return raw is String && raw.isNotEmpty ? raw : null;
  }

  String? _resolveContinueSessionRootSessionId(
    WorkflowDefinition definition,
    WorkflowStep step,
    WorkflowContext context,
  ) {
    final rootStep = continuedSessionRootStep(definition, step);
    if (rootStep == null) return null;
    final raw = context['${rootStep.id}.sessionId'];
    return raw is String && raw.isNotEmpty ? raw : null;
  }

  // ── One-shot follow-up + structured output helpers ──────────────────────────

  List<String> _buildOneShotFollowUpPrompts(
    WorkflowStep step,
    WorkflowContext context,
    Map<String, OutputConfig>? effectiveOutputs, {
    required List<String> outputKeys,
    bool finalizerHandlesOutputs = false,
    MapContext? mapCtx,
  }) => workflow_task_factory.buildOneShotFollowUpPrompts(
    step,
    context,
    effectiveOutputs,
    outputKeys: outputKeys,
    finalizerHandlesOutputs: finalizerHandlesOutputs,
    mapCtx: mapCtx,
    templateEngine: _templateEngine,
    skillPromptBuilder: _skillPromptBuilder,
  );
}
