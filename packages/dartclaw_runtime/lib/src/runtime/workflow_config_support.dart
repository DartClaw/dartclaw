import 'package:dartclaw_core/dartclaw_core.dart' show HarnessFactory;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowDefinitionValidator, WorkflowRoleDefault, WorkflowRoleDefaults;

/// What a definition is judged against: a start, `workflow list`, `show` and
/// `validate` all take it from here, so none accepts a definition another
/// refuses.
///
/// Probes the capabilities of [harnessFactory]'s providers without spawning one.
({WorkflowDefinitionValidator validator, Set<String> continuityProviders}) workflowValidationFromConfig(
  DartclawConfig config,
  HarnessFactory harnessFactory,
) => (
  validator: WorkflowDefinitionValidator(
    roleDefaults: workflowRoleDefaultsFromConfig(config),
    defaultProvider: config.agent.provider,
  ),
  continuityProviders: harnessFactory.probeContinuityProviders(),
);

WorkflowRoleDefaults workflowRoleDefaultsFromConfig(DartclawConfig config) {
  final defaults = config.workflow.defaults;
  return WorkflowRoleDefaults(
    workflow: _roleDefault(defaults.workflow),
    planner: _roleDefault(defaults.planner),
    executor: _roleDefault(defaults.executor),
    reviewer: _roleDefault(defaults.reviewer),
  );
}

WorkflowRoleDefault _roleDefault(WorkflowRoleModelConfig config) {
  return WorkflowRoleDefault(provider: config.provider, model: config.model, effort: config.effort);
}
