import 'step_config_resolver.dart';
import 'workflow_definition.dart';

/// The provider, model and effort one agent step runs with, as configured.
final class const AgentStepProjection({
  required final String id,
  required final String name,
  required final StepValue provider,
  required final StepValue model,
  required final StepValue effort,
}) {
  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'provider': provider.toJson(),
    'model': model.toJson(),
    'effort': effort.toJson(),
  };
}

/// Projects every agent step of [definition], those inside a foreach, loop or
/// parallel group included, in authored order.
///
/// [definition] is the registered one: with its `stepDefaults` baked in, a
/// value they supply would read as the step's own.
List<AgentStepProjection> projectAgentSteps(
  WorkflowDefinition definition, {
  required WorkflowRoleDefaults roleDefaults,
  required StepLaunchDefaults launchDefaults,
}) => [
  for (final step in definition.steps)
    if (step.taskType == WorkflowTaskType.agent)
      switch (resolveEffectiveStepConfig(
        definition,
        step,
        roleDefaults: roleDefaults,
        launchDefaults: launchDefaults,
      )) {
        EffectiveStepConfig(:final provider, :final model, :final effort) => AgentStepProjection(
          id: step.id,
          name: step.name,
          provider: provider,
          model: model,
          effort: effort,
        ),
      },
];
