import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import '../skills/provider_auth_preflight.dart';
import 'skill_introspector.dart';
import 'step_config_resolver.dart';
import 'workflow_context.dart';
import 'workflow_definition.dart';

final class WorkflowSkillPreflightResult {
  final Map<String, Map<String, String>> _visibleByProviderAndAuthored;

  const new _(this._visibleByProviderAndAuthored);

  static const empty = WorkflowSkillPreflightResult._(<String, Map<String, String>>{});

  String visibleSkillFor({required String? provider, required String skill}) {
    if (provider == null || provider.trim().isEmpty) return skill;
    return _visibleByProviderAndAuthored[provider]?[skill] ?? skill;
  }
}

String? _resolvedPreflightProvider({
  required WorkflowDefinition definition,
  required WorkflowStep step,
  required WorkflowSkillPreflightConfig skillPreflightConfig,
  required WorkflowRoleDefaults roleDefaults,
}) => resolveEffectiveStepConfig(
  definition,
  step,
  roleDefaults: roleDefaults,
  launchDefaults: skillPreflightConfig.launchDefaults,
).provider.value?.trim();

const _containerSkillsNote =
    'Workflow steps run in containers, which carry no skills. Set tasks.execution: host (or turn container isolation '
    'off) to run steps that use skills.';

Future<WorkflowSkillPreflightResult> preflightWorkflowSkillRefs({
  required WorkflowDefinition definition,
  required SkillIntrospector? introspector,
  required WorkflowSkillPreflightConfig skillPreflightConfig,
  required WorkflowRoleDefaults roleDefaults,
  required WorkflowContext context,
  ProviderAuthPreflight? providerAuthPreflight,
}) async {
  if (introspector == null) return WorkflowSkillPreflightResult.empty;

  // The steps that name each skill, per provider.
  final refsByProvider = <String, Map<String, List<String>>>{};

  void addSkillRef(WorkflowStep step, String skill) {
    final provider = _resolvedPreflightProvider(
      definition: definition,
      step: step,
      skillPreflightConfig: skillPreflightConfig,
      roleDefaults: roleDefaults,
    );
    if (provider == null || provider.isEmpty) {
      throw WorkflowPreflightException(
        'Step "${step.id}" references skill "$skill" but no provider is configured for runtime preflight.',
      );
    }
    if (!skillPreflightConfig.isProviderConfigured(provider)) {
      throw WorkflowPreflightException(
        'Step "${step.id}" references skill "$skill" for provider "$provider", '
        'but provider "$provider" is not configured for runtime preflight.',
      );
    }
    ((refsByProvider[provider] ??= {})[skill] ??= []).add(step.id);
  }

  for (final step in definition.steps) {
    final skill = step.skill;
    if (skill == null || step.taskType != WorkflowTaskType.agent) continue;
    addSkillRef(step, skill);
  }

  for (final step in syntheticWorkflowSkillSteps(definition, context: context, roleDefaults: roleDefaults)) {
    addSkillRef(step, step.skill!);
  }

  if (skillPreflightConfig.stepsRunInContainer && refsByProvider.isNotEmpty) {
    throw WorkflowPreflightException(
      [
        _containerSkillsNote,
        for (final MapEntry(key: provider, value: skills) in refsByProvider.entries)
          'Missing skills for provider "$provider": ${(skills.keys.toList()..sort()).join(', ')}.',
      ].join(' '),
    );
  }

  // Probe provider auth over the same referenced-provider set, before any skill
  // introspection spawn, so a logged-out CLI aborts with actionable guidance
  // instead of surfacing a cryptic mid-introspection 401.
  if (providerAuthPreflight != null) {
    await _preflightProviderAuth(providerAuthPreflight, refsByProvider.keys, skillPreflightConfig);
  }

  final visibleByProviderAndAuthored = <String, Map<String, String>>{};
  for (final entry in refsByProvider.entries) {
    final provider = entry.key;
    final executable = skillPreflightConfig.executableFor(provider);
    final providerOptions = skillPreflightConfig.optionsFor(provider);
    final skillsByPlugin = <RequiredSkillPlugin, List<String>>{};
    final listedSkills = <String>[];
    for (final skill in entry.value.keys) {
      final plugin = _requiredPluginFor(skill, skillPreflightConfig);
      (plugin == null ? listedSkills : skillsByPlugin[plugin] ??= []).add(skill);
    }
    for (final MapEntry(key: plugin, value: skills) in skillsByPlugin.entries) {
      final String? failure;
      try {
        failure = await _pluginFailure(plugin, provider: provider, introspector: introspector, skillPreflightConfig);
      } catch (e) {
        throw WorkflowPreflightException(
          'Plugin check failed for provider "$provider"${_executableContext(executable)}: $e',
        );
      }
      if (failure != null) {
        throw WorkflowPreflightException('$failure Needed by: ${(skills..sort()).join(', ')}.');
      }
      for (final skill in skills) {
        final unknown = _unknownSkillFailure(plugin, skill);
        if (unknown == null) continue;
        final steps = entry.value[skill]!.map((id) => '"$id"').join(', ');
        throw WorkflowPreflightException('Unknown skill "$skill" in step $steps. $unknown');
      }
    }
    if (listedSkills.isEmpty) continue;

    final Set<String> available;
    try {
      available = await introspector.listAvailable(
        provider: provider,
        executable: executable,
        providerOptions: providerOptions,
      );
    } on WorkflowPreflightException {
      rethrow;
    } catch (e) {
      throw WorkflowPreflightException(
        'Skill introspection failed for provider "$provider"${_executableContext(executable)}: $e',
      );
    }
    // Resolve the effective family the same way the introspector probed for
    // skills (configured family option, then executable-name fallback) so a
    // custom provider alias that wraps codex translates namespaced skill refs
    // instead of being rejected.
    final family = ProviderIdentity.resolveFamily(provider, options: providerOptions, executable: executable);
    final visibleByAuthored = <String, String>{};
    final missing = <String>[];
    for (final skill in listedSkills) {
      final visible = _providerVisibleSkillName(family: family, authoredSkill: skill, available: available);
      if (visible == null) {
        missing.add(_missingSkillLabel(family: family, authoredSkill: skill));
      } else {
        visibleByAuthored[skill] = visible;
      }
    }
    missing.sort();
    if (missing.isNotEmpty) {
      throw WorkflowPreflightException(
        'Missing skills for provider "$provider": ${missing.join(', ')}. '
        'Available: ${available.length} skills.',
      );
    }
    visibleByProviderAndAuthored[provider] = visibleByAuthored;
  }
  return WorkflowSkillPreflightResult._(visibleByProviderAndAuthored);
}

/// A single unresolvable skill reference discovered by [checkWorkflowSkillRefs].
final class WorkflowSkillCheckWarning {
  final String stepId;
  final String skill;
  final String provider;

  /// Why the skill's plugin does not provide it, or `null` when the provider
  /// just does not list the skill.
  final String? pluginFailure;

  const new({required this.stepId, required this.skill, required this.provider, this.pluginFailure});
}

/// Result of a non-throwing skill-resolution check for `workflow validate
/// --skills`: [unresolved] skill refs surface as warnings, [probeNotes] carry
/// degradation reasons (missing provider CLI, unconfigured provider, probe
/// failure) so the command never hard-fails on machine state.
final class WorkflowSkillCheckResult {
  final List<WorkflowSkillCheckWarning> unresolved;
  final List<String> probeNotes;

  const new({required this.unresolved, required this.probeNotes});
}

/// Probes each agent step's authored skill ref against its resolved provider and
/// reports which refs the provider cannot see — the diagnostic sibling of
/// [preflightWorkflowSkillRefs] that degrades instead of throwing.
///
/// Reuses the same provider resolution, plugin check and provider-visible-name
/// translation as the executor preflight, so a ref that would dispatch cleanly
/// never warns and vice versa. Any provider the probe cannot reach
/// (missing/unconfigured provider, introspection failure) degrades to a
/// [WorkflowSkillCheckResult.probeNotes] entry; its steps are not reported as
/// unresolved, unless a step names a skill its [RequiredSkillPlugin] lacks,
/// which needs no probe.
Future<WorkflowSkillCheckResult> checkWorkflowSkillRefs({
  required WorkflowDefinition definition,
  required SkillIntrospector introspector,
  required WorkflowSkillPreflightConfig skillPreflightConfig,
  required WorkflowRoleDefaults roleDefaults,
}) async {
  final refs = <({String stepId, String skill, String provider})>[];
  final probeNotes = <String>[];

  void addRef(WorkflowStep step, String skill) {
    final provider = _resolvedPreflightProvider(
      definition: definition,
      step: step,
      skillPreflightConfig: skillPreflightConfig,
      roleDefaults: roleDefaults,
    );
    if (provider == null || provider.isEmpty) {
      probeNotes.add('Step "${step.id}" references skill "$skill" but no provider is configured; not checked.');
      return;
    }
    if (!skillPreflightConfig.isProviderConfigured(provider)) {
      probeNotes.add(
        'Step "${step.id}" references skill "$skill" for provider "$provider", '
        'which is not configured for skill preflight; not checked.',
      );
      return;
    }
    refs.add((stepId: step.id, skill: skill, provider: provider));
  }

  for (final step in definition.steps) {
    final skill = step.skill;
    if (skill == null || step.taskType != WorkflowTaskType.agent) continue;
    addRef(step, skill);
  }

  // Runtime preflight resolves synthetic merge-resolve skill steps too, so the
  // validate-time check must cover them or a workflow can pass `validate
  // --skills` yet fail runtime preflight on a provider that cannot see the
  // synthetic skill.
  for (final step in syntheticWorkflowSkillSteps(definition, context: WorkflowContext(), roleDefaults: roleDefaults)) {
    addRef(step, step.skill!);
  }

  WorkflowSkillCheckWarning unresolvedRef(
    ({String stepId, String skill, String provider}) ref, {
    String? pluginFailure,
  }) => WorkflowSkillCheckWarning(
    stepId: ref.stepId,
    skill: ref.skill,
    provider: ref.provider,
    pluginFailure: pluginFailure,
  );

  if (skillPreflightConfig.stepsRunInContainer) {
    if (refs.isNotEmpty) probeNotes.add(_containerSkillsNote);
    return WorkflowSkillCheckResult(unresolved: refs.map(unresolvedRef).toList(), probeNotes: probeNotes);
  }

  final unresolved = <WorkflowSkillCheckWarning>[];
  final availableByProvider = <String, Future<Set<String>?>>{};
  final failureByPlugin = <(String, RequiredSkillPlugin), Future<String?>>{};
  for (final ref in refs) {
    final provider = ref.provider;
    final executable = skillPreflightConfig.executableFor(provider);
    final providerOptions = skillPreflightConfig.optionsFor(provider);

    /// [probe]'s answer, or `null` with a note when it fails.
    Future<T?> orNote<T>(Future<T> Function() probe) async {
      try {
        return await probe();
      } catch (e) {
        probeNotes.add(
          'Skill resolution for provider "$provider"${_executableContext(executable)} could not be checked: $e',
        );
        return null;
      }
    }

    final plugin = _requiredPluginFor(ref.skill, skillPreflightConfig);
    if (plugin != null) {
      final failure =
          await (failureByPlugin[(provider, plugin)] ??= orNote<String?>(
            () => _pluginFailure(plugin, provider: provider, introspector: introspector, skillPreflightConfig),
          )) ??
          _unknownSkillFailure(plugin, ref.skill);
      if (failure != null) unresolved.add(unresolvedRef(ref, pluginFailure: failure));
      continue;
    }
    final available = await (availableByProvider[provider] ??= orNote(
      () => introspector.listAvailable(provider: provider, executable: executable, providerOptions: providerOptions),
    ));
    if (available == null) continue;
    final visible = _providerVisibleSkillName(
      family: ProviderIdentity.resolveFamily(provider, options: providerOptions, executable: executable),
      authoredSkill: ref.skill,
      available: available,
    );
    if (visible == null) unresolved.add(unresolvedRef(ref));
  }
  return WorkflowSkillCheckResult(unresolved: unresolved, probeNotes: probeNotes);
}

RequiredSkillPlugin? _requiredPluginFor(String skill, WorkflowSkillPreflightConfig config) {
  final separator = skill.indexOf(':');
  return separator <= 0 ? null : config.requiredPlugins[skill.substring(0, separator)];
}

/// Why [provider] cannot run the skills of [plugin] and what fixes it, or
/// `null` when the plugin is installed, loads, is enabled and at the required version.
///
/// The recovery comes early because the CLI bounds a run's error line.
Future<String?> _pluginFailure(
  RequiredSkillPlugin plugin,
  WorkflowSkillPreflightConfig config, {
  required String provider,
  required SkillIntrospector introspector,
}) async {
  final executable = config.executableFor(provider);
  final providerOptions = config.optionsFor(provider);
  final family = ProviderIdentity.resolveFamily(provider, options: providerOptions, executable: executable);
  final remedies = plugin.remediesByFamily[family];
  if (remedies == null) {
    return 'Plugin ${plugin.pluginId} does not load on provider "$provider". Run the step on: '
        '${plugin.remediesByFamily.keys.join(', ')}.';
  }
  final state = await introspector.pluginState(
    provider: provider,
    pluginId: plugin.pluginId,
    executable: executable,
    providerOptions: providerOptions,
  );
  return switch (state) {
    PluginState(visibility: .hiddenBySettings) =>
      'Provider "$provider" hides user plugins, so plugin ${plugin.pluginId} is not visible. ${remedies.unhide}.',
    PluginState(visibility: .notInstalled) =>
      'Plugin ${plugin.pluginId} is not installed for provider "$provider"; ${plugin.version} is required. '
          'Run `${remedies.install}`.',
    PluginState(visibility: .broken, :final problem) =>
      'Plugin ${plugin.pluginId} does not load on provider "$provider" ($problem).',
    PluginState(:final version) when version != plugin.version =>
      'Plugin ${plugin.pluginId} is $version for provider "$provider"; ${plugin.version} is required. '
          'Run `${remedies.update}`.',
    PluginState(visibility: .disabled) =>
      'Plugin ${plugin.pluginId} is disabled for provider "$provider". Run `${remedies.enable}`.',
    PluginState(visibility: .enabled) => null,
  };
}

/// Why [plugin] cannot provide [skill] even when it passes its check, or `null`
/// when it carries the skill.
///
/// [RequiredSkillPlugin.skills] decides, not the harness: Claude Code leaves a
/// skill marked `disable-model-invocation` out of its skill list, and both
/// harnesses answer an unknown plugin skill in prose and end the turn normally.
String? _unknownSkillFailure(RequiredSkillPlugin plugin, String skill) {
  if (plugin.skills.contains(skill.substring(skill.indexOf(':') + 1))) return null;
  return 'Plugin ${plugin.pluginId} ${plugin.version} has no such skill. It has: ${plugin.skills.join(', ')}.';
}

String _executableContext(String? executable) => executable == null ? '' : ' using "$executable"';

Future<void> _preflightProviderAuth(
  ProviderAuthPreflight preflight,
  Iterable<String> providers,
  WorkflowSkillPreflightConfig config,
) async {
  for (final provider in providers) {
    final result = await preflight.evaluate(
      provider: provider,
      executable: config.executableFor(provider),
      providerOptions: config.optionsFor(provider),
    );
    if (!result.authenticated) {
      throw WorkflowPreflightException(
        result.remediationMessage ?? 'Workflow provider "$provider" is not authenticated.',
      );
    }
  }
}

String? _providerVisibleSkillName({
  required String family,
  required String authoredSkill,
  required Set<String> available,
}) {
  if (available.contains(authoredSkill)) return authoredSkill;
  for (final candidate in _providerVisibleSkillCandidates(family: family, authoredSkill: authoredSkill)) {
    if (available.contains(candidate)) return candidate;
  }
  return null;
}

String _missingSkillLabel({required String family, required String authoredSkill}) {
  final candidates = _providerVisibleSkillCandidates(family: family, authoredSkill: authoredSkill).toList();
  if (candidates.isEmpty) return authoredSkill;
  return '$authoredSkill (searched as ${candidates.join(', ')})';
}

Iterable<String> _providerVisibleSkillCandidates({required String family, required String authoredSkill}) sync* {
  // The codex family exposes namespaced skills (`<ns>:<skill>`) under a
  // hyphenated provider-visible name (`<ns>-<skill>`). Generalize over any
  // namespace prefix so the translation carries no framework-specific literal
  // while remaining behavior-preserving for existing refs.
  if (family != ProviderIdentity.codex) return;
  final separator = authoredSkill.indexOf(':');
  if (separator <= 0 || separator == authoredSkill.length - 1) return;
  yield '${authoredSkill.substring(0, separator)}-${authoredSkill.substring(separator + 1)}';
}
