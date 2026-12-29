import 'package:dartclaw_kernel/dartclaw_kernel.dart' show ProviderIdentity;

import 'merge_resolve_attempt_artifact.dart' show mergeResolveSkill, mergeResolveStepId;
import 'workflow_context.dart';
import 'workflow_definition.dart';

const workflowRoleDefaultAlias = '@workflow';
const plannerRoleDefaultAlias = '@planner';
const executorRoleDefaultAlias = '@executor';
const reviewerRoleDefaultAlias = '@reviewer';
const workflowRoleDefaultAliases = {
  workflowRoleDefaultAlias,
  plannerRoleDefaultAlias,
  executorRoleDefaultAlias,
  reviewerRoleDefaultAlias,
};

/// Provider/model defaults for workflow execution roles.
class WorkflowRoleDefault {
  final String? provider;
  final String? model;
  final String? effort;

  const new({this.provider, this.model, this.effort});
}

/// Runtime role defaults used when workflow YAML references `@workflow`,
/// `@planner`, `@executor`, or `@reviewer`.
class WorkflowRoleDefaults {
  final WorkflowRoleDefault workflow;
  final WorkflowRoleDefault planner;
  final WorkflowRoleDefault executor;
  final WorkflowRoleDefault reviewer;

  const new({
    this.workflow = const WorkflowRoleDefault(),
    this.planner = const WorkflowRoleDefault(),
    this.executor = const WorkflowRoleDefault(),
    this.reviewer = const WorkflowRoleDefault(),
  });

  /// The model of the role [alias] names, else the `workflow` role's, or null
  /// when the role that sets it does not run on [provider]: a model applies only
  /// on the provider it is set for. A role without a provider runs on
  /// [defaultProvider].
  StepValue? _model(String alias, {required String? provider, required String? defaultProvider}) {
    final found = _lookup(alias, (role) => role.model);
    if (found == null) return null;
    final setFor = _lookup('@${found.role}', (role) => role.provider)?.value ?? defaultProvider;
    return _isSameProvider(setFor, provider) ? found : null;
  }

  /// The value [field] reads from the role [alias] names, else from the
  /// `workflow` role, or null when neither sets it.
  StepValue? _lookup(String alias, String? Function(WorkflowRoleDefault) field) {
    final named = switch (alias) {
      plannerRoleDefaultAlias => planner,
      executorRoleDefaultAlias => executor,
      reviewerRoleDefaultAlias => reviewer,
      _ => workflow,
    };
    if (field(named) case final value?) return StepValue(value, .roleDefault, role: alias.substring(1));
    if (field(workflow) case final value?) {
      return StepValue(value, .roleDefault, role: workflowRoleDefaultAlias.substring(1));
    }
    return null;
  }
}

/// Where a step's provider, model or effort comes from.
enum StepValueSource {
  /// The step's own field.
  step,

  /// The first `stepDefaults` entry matching the step.
  stepDefault,

  /// A role default from the config, reached through a role alias.
  roleDefault,

  /// `agent.provider`, and what a worker launches with when nothing above sets
  /// a value.
  providerDefault,
}

/// A step's provider, model or effort and where it comes from.
///
/// [value] is null only when nothing sets it, which leaves the choice to the
/// harness. [role] names the config role that supplied a
/// [StepValueSource.roleDefault]. [fromStep] names the step whose provider a
/// continued session inherits; [source] then says where that step got it.
final class const StepValue(
  final String? value,
  final StepValueSource source, {
  final String? role,
  final String? fromStep,
}) {
  Map<String, Object?> toJson() => {'value': value, 'source': source.name, 'role': ?role, 'fromStep': ?fromStep};
}

/// The provider, model and effort a worker launches with when a step sets none.
///
/// The model is set for that provider: a worker on another one launches with
/// its harness's own. The effort applies to every worker.
typedef StepLaunchDefaults = ({String? provider, String? model, String? effort});

/// What a step, its first matching [StepConfigDefault] entry and the role
/// defaults set, before any launch default but the provider a role without one
/// runs on. Per-step explicit values win.
class ResolvedStepConfig {
  final StepValue? providerSetting;
  final StepValue? modelSetting;
  final StepValue? effortSetting;
  final int? maxTokens;
  final int? maxRetries;
  final int? timeoutSeconds;
  final int? turnTimeoutSeconds;
  final List<String>? allowedTools;

  const new({
    this.providerSetting,
    this.modelSetting,
    this.effortSetting,
    this.maxTokens,
    this.maxRetries,
    this.timeoutSeconds,
    this.turnTimeoutSeconds,
    this.allowedTools,
  });

  String? get provider => providerSetting?.value;
  String? get model => modelSetting?.value;
  String? get effort => effortSetting?.value;
}

/// The provider, model and effort execution uses for an agent step.
///
/// [settings] is what the step's own configuration resolves to; a null model or
/// effort there is left to the worker, which launches with [model] or [effort].
final class const EffectiveStepConfig({
  required final ResolvedStepConfig settings,
  required final StepValue provider,
  required final StepValue model,
  required final StepValue effort,
});

/// Returns true if [pattern] glob-matches [stepId].
///
/// Supports `*` as a wildcard matching zero or more characters.
/// No other special characters (`?`, `**`, `[...]`) are supported.
/// Step IDs are expected to be kebab-case (e.g. `review-code`).
bool globMatchStepId(String pattern, String stepId) {
  if (!pattern.contains('*')) return pattern == stepId;
  // Translate * to .* and anchor the pattern.
  final regexStr = pattern.split('*').map(RegExp.escape).join('.*');
  return RegExp('^$regexStr\$').hasMatch(stepId);
}

/// The first of [defaults] whose [StepConfigDefault.match] glob-matches
/// [stepId], or null. First match wins; entries are not merged.
StepConfigDefault? matchingStepDefault(String stepId, List<StepConfigDefault>? defaults) =>
    defaults?.where((entry) => globMatchStepId(entry.match, stepId)).firstOrNull;

/// Resolves what [step] is configured with, given optional [defaults].
///
/// Per-step explicit fields take precedence over the fields of the one entry
/// [matchingStepDefault] returns. Role aliases resolve against [roleDefaults],
/// and stay as authored without it; a role that sets no provider runs on
/// [defaultProvider]. [sessionProvider] is the provider of the session [step]
/// continues, which a role's model must be set for instead of the step's own.
ResolvedStepConfig resolveStepConfig(
  WorkflowStep step,
  List<StepConfigDefault>? defaults, {
  WorkflowRoleDefaults? roleDefaults,
  String? defaultProvider,
  String? sessionProvider,
}) {
  final matched = matchingStepDefault(step.id, defaults);
  final authoredProvider = _authored(step.provider, matched?.provider);
  final authoredModel = _authored(step.model, matched?.model);
  final provider = roleDefaults != null && _isRoleAlias(authoredProvider)
      ? roleDefaults._lookup(authoredProvider!.value!, (role) => role.provider) ??
            (defaultProvider == null ? null : StepValue(defaultProvider, .providerDefault))
      : authoredProvider;
  return ResolvedStepConfig(
    providerSetting: provider,
    modelSetting: roleDefaults != null && _isRoleAlias(authoredModel)
        ? roleDefaults._model(
            authoredModel!.value!,
            provider: sessionProvider ?? provider?.value ?? defaultProvider,
            defaultProvider: defaultProvider,
          )
        : authoredModel,
    effortSetting:
        _authored(step.effort, matched?.effort) ??
        // The provider's role alias brings its role's effort along.
        (roleDefaults != null && _isRoleAlias(authoredProvider)
            ? roleDefaults._lookup(authoredProvider!.value!, (role) => role.effort)
            : null),
    maxTokens: step.maxTokens,
    maxRetries: step.maxRetries ?? matched?.maxRetries,
    timeoutSeconds: step.timeoutSeconds ?? matched?.timeoutSeconds,
    turnTimeoutSeconds: step.turnTimeoutSeconds ?? matched?.turnTimeoutSeconds,
    allowedTools: step.allowedTools ?? matched?.allowedTools,
  );
}

StepValue? _authored(String? own, String? fromDefault) {
  if (own != null) return StepValue(own, .step);
  if (fromDefault != null) return StepValue(fromDefault, .stepDefault);
  return null;
}

bool _isSameProvider(String? a, String? b) =>
    a == null || b == null ? a == b : ProviderIdentity.normalize(a) == ProviderIdentity.normalize(b);

bool _isRoleAlias(StepValue? setting) => workflowRoleDefaultAliases.contains(setting?.value);

/// The provider, model and effort execution uses for [step] of [definition],
/// whose `stepDefaults` must still be in place.
///
/// The one owner of the provider rule: a step that continues a session runs on
/// the provider set for the step that opened it, else on its own, else on the
/// default provider. Model and effort are the step's own, else the launch
/// defaults, whose model applies on the default provider only.
EffectiveStepConfig resolveEffectiveStepConfig(
  WorkflowDefinition definition,
  WorkflowStep step, {
  required WorkflowRoleDefaults roleDefaults,
  required StepLaunchDefaults launchDefaults,
}) {
  ResolvedStepConfig settingsOf(WorkflowStep step, {String? sessionProvider}) => resolveStepConfig(
    step,
    definition.stepDefaults,
    roleDefaults: roleDefaults,
    defaultProvider: launchDefaults.provider,
    sessionProvider: sessionProvider,
  );
  final root = continuedSessionRootStep(definition, step);
  final rootProvider = root == null ? null : settingsOf(root).providerSetting;
  final settings = settingsOf(step, sessionProvider: rootProvider?.value);
  final provider = rootProvider != null
      ? StepValue(rootProvider.value, rootProvider.source, role: rootProvider.role, fromStep: root!.id)
      : settings.providerSetting ?? StepValue(launchDefaults.provider, .providerDefault);
  return EffectiveStepConfig(
    settings: settings,
    provider: provider,
    model:
        settings.modelSetting ??
        StepValue(
          _isSameProvider(launchDefaults.provider, provider.value) ? launchDefaults.model : null,
          .providerDefault,
        ),
    effort: settings.effortSetting ?? StepValue(launchDefaults.effort, .providerDefault),
  );
}

/// The step that opened the session [step] continues, or null when [step]
/// continues none or its chain names no such step.
WorkflowStep? continuedSessionRootStep(WorkflowDefinition definition, WorkflowStep step) {
  final visited = <String>{step.id};
  var current = step;

  while (current.continueSession != null) {
    final targetStepId = _continuedStepId(definition, current);
    if (targetStepId == null || !visited.add(targetStepId)) return null;
    final targetStep = definition.steps.where((candidate) => candidate.id == targetStepId).firstOrNull;
    if (targetStep == null) return null;
    if (targetStep.continueSession == null) return targetStep;
    current = targetStep;
  }

  return null;
}

String? _continuedStepId(WorkflowDefinition definition, WorkflowStep step) {
  final ref = step.continueSession;
  if (ref != '@previous') return ref;
  final index = definition.steps.indexWhere((candidate) => candidate.id == step.id);
  return index > 0 ? definition.steps[index - 1].id : null;
}

/// The skill steps the engine adds to [definition]: the first merge-resolve
/// attempt of each foreach step, under the id that attempt runs with.
Iterable<WorkflowStep> syntheticWorkflowSkillSteps(
  WorkflowDefinition definition, {
  required WorkflowContext context,
  required WorkflowRoleDefaults roleDefaults,
}) sync* {
  final strategy = definition.gitStrategy;
  if (strategy?.mergeResolve.enabled != true) return;
  for (final step in definition.steps.where((step) => step.isForeachController)) {
    yield WorkflowStep(
      id: mergeResolveStepId(step.id, iteration: 0, attempt: 1),
      name: 'merge-resolve preflight',
      skill: mergeResolveSkill,
      prompts: const ['preflight'],
    );
  }
}
