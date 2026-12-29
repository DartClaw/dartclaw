import 'package:dartclaw_core/dartclaw_core.dart' show ProjectService;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DartclawConfig;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        AgentStepProjection,
        WorkflowDefinitionOrigin,
        WorkflowDefinitionResolver,
        WorkflowDefinitionSource,
        projectAgentSteps;

import 'workflow_config_support.dart';
import 'workflow_definition_lookup.dart';
import 'workflow_skill_preflight_config.dart';

const _configuredValuesNote =
    "# Each agent step's provider, model and effort are the values configured now, not what a harness reported.\n";

/// What a start of one workflow would run, for `workflow show` and the
/// definitions route.
final class const WorkflowPreview({
  required final String name,
  required final WorkflowDefinitionOrigin origin,

  /// The authored text, or the resolved definition when [steps] is set.
  required final String yaml,

  /// The agent steps of a resolved preview; null for the authored text.
  final List<AgentStepProjection>? steps,
}) {
  Map<String, Object?> toJson() => {
    'yaml': yaml,
    'definition': {'name': name, 'source': origin.source.name, 'project': ?origin.projectId, 'path': origin.path},
    if (steps case final steps?) ...{
      'stepValues': 'configured',
      'steps': [for (final step in steps) step.toJson()],
    },
  };
}

/// Raised when a preview is narrowed to a step its workflow does not have.
final class const WorkflowStepNotFoundException({required final String stepId, required final String workflow})
    implements Exception {
  String get message => 'Step "$stepId" not found in workflow "$workflow"';

  @override
  String toString() => message;
}

/// Previews what a start of [name] with the same [projectId], [variables] and
/// [inCurrentCheckout] runs, or null when no such workflow exists.
///
/// The definition is [resolveLaunchDefinition]'s, so a project's own definition
/// that fails to load throws here as it does there, and so does a project that
/// does not exist ([LaunchProjectNotFoundError]). With [resolved] the YAML has
/// `stepDefaults`, [variables] and the run's project applied and each agent
/// step's effective provider, model and effort from [config]; [stepId] then
/// narrows it to one step and those it contains, or throws
/// [WorkflowStepNotFoundException].
Future<WorkflowPreview?> previewWorkflow(
  WorkflowDefinitionSource definitions,
  ProjectService? projects,
  DartclawConfig config,
  String name, {
  String? projectId,
  Map<String, String> variables = const {},
  bool resolved = false,
  String? stepId,
  bool inCurrentCheckout = false,
}) async {
  final launchProject = await resolveLaunchProjectId(
    projects,
    projectId: projectId,
    variables: variables,
    inCurrentCheckout: inCurrentCheckout,
  );
  final definition = definitions.getByName(name, projectId: launchProject);
  final origin = definitions.originOf(name, projectId: launchProject);
  if (definition == null || origin == null) return null;

  // A start binds a declared PROJECT to its project, after applying the
  // variable's own default, which picks no definition.
  final projectVariable = definition.variables['PROJECT'];
  final boundProject = await resolveLaunchProjectId(
    projects,
    projectId: projectId,
    variables: {'PROJECT': ?projectVariable?.defaultValue, ...variables},
    inCurrentCheckout: inCurrentCheckout,
  );
  // A named `_local` depends on the directory the start's runtime runs in, unknown here.
  if (projects != null &&
      boundProject != null &&
      boundProject != '_local' &&
      await projects.get(boundProject) == null) {
    throw LaunchProjectNotFoundError(boundProject);
  }

  const resolver = WorkflowDefinitionResolver();
  if (!resolved) {
    final yaml = definitions.authoredYaml(name, projectId: launchProject) ?? resolver.emitYaml(definition);
    return WorkflowPreview(name: name, origin: origin, yaml: yaml);
  }

  final projected = {
    for (final step in projectAgentSteps(
      definition,
      roleDefaults: workflowRoleDefaultsFromConfig(config),
      launchDefaults: buildWorkflowSkillPreflightConfig(config).launchDefaults,
    ))
      step.id: step,
  };
  final merged = resolver.resolve(
    definition,
    variableBindings: {...variables, if (projectVariable != null) 'PROJECT': ?boundProject},
  );
  var shown = merged.copyWith(
    steps: [
      for (final step in merged.steps)
        switch (projected[step.id]) {
          final values? => step.copyWith(
            provider: values.provider.value,
            model: values.model.value,
            effort: values.effort.value,
          ),
          null => step,
        },
    ],
  );
  if (stepId != null && stepId.isNotEmpty) {
    final slice = resolver.sliceStep(shown, stepId);
    if (slice == null) throw WorkflowStepNotFoundException(stepId: stepId, workflow: name);
    shown = slice;
  }
  return WorkflowPreview(
    name: name,
    origin: origin,
    yaml: '$_configuredValuesNote${resolver.emitYaml(shown)}',
    steps: [for (final step in shown.steps) ?projected[step.id]],
  );
}
