import 'step_config_resolver.dart' show StepLaunchDefaults;

const skillIntrospectionPrompt = 'List all available skills. Respond only with a list of skill names, one per line.';

/// Runtime probe for provider-visible skill references.
abstract interface class SkillIntrospector {
  Future<Set<String>> listAvailable({
    required String provider,
    String? executable,
    Map<String, dynamic> providerOptions = const <String, dynamic>{},
  });

  /// What the provider's harness reports about the plugin [pluginId]
  /// (`<plugin>@<marketplace>`).
  Future<PluginState> pluginState({
    required String provider,
    required String pluginId,
    String? executable,
    Map<String, dynamic> providerOptions = const <String, dynamic>{},
  });
}

enum PluginVisibility { notInstalled, hiddenBySettings, broken, disabled, enabled }

/// One plugin as a provider's workflow sessions see it.
final class PluginState {
  final PluginVisibility visibility;

  /// The version its sessions run, or `null` when they run none.
  final String? version;

  /// What the harness reports about a [PluginVisibility.broken] plugin, else
  /// `null`.
  final String? problem;

  const new notInstalled() : visibility = .notInstalled, version = null, problem = null;

  /// The provider's settings keep the user's plugins out of its sessions.
  const new hiddenBySettings() : visibility = .hiddenBySettings, version = null, problem = null;

  /// Installed, but the harness cannot load it.
  const new broken(String this.problem) : visibility = .broken, version = null;

  const new installed({required String this.version, required bool enabled})
    : visibility = enabled ? .enabled : .disabled,
      problem = null;
}

/// The plugin that carries a skill namespace, and what a run requires of it.
final class RequiredSkillPlugin {
  /// `<plugin>@<marketplace>`.
  final String pluginId;

  /// The one version a run accepts.
  final String version;

  /// The skills the plugin carries at [version], without the namespace.
  final Set<String> skills;

  /// The way out of each failed check, per provider family.
  final Map<String, SkillPluginRemedies> remediesByFamily;

  const new({required this.pluginId, required this.version, required this.skills, required this.remediesByFamily});
}

/// What fixes each failed plugin check on one harness: shell commands, and for
/// [unhide] the provider setting to change.
final class SkillPluginRemedies {
  final String install;
  final String update;
  final String enable;
  final String unhide;

  const new({required this.install, required this.update, required this.enable, required this.unhide});
}

final class WorkflowPreflightException implements Exception {
  final String message;

  const new(this.message);

  @override
  String toString() => message;
}

final class WorkflowSkillPreflightConfig {
  final String? defaultProvider;

  /// The model a worker on [defaultProvider] and the effort every worker
  /// launches with.
  final String? defaultModel;
  final String? defaultEffort;
  final Map<String, String> providerExecutables;
  final Map<String, Map<String, dynamic>> providerOptions;
  final Set<String> configuredProviders;

  /// Whether workflow steps run in containers, which carry no skills: a host
  /// probe would pass refs such a step cannot activate.
  final bool stepsRunInContainer;

  /// The plugin each skill namespace comes from, for the namespaces whose
  /// skills run only from one exact plugin version.
  final Map<String, RequiredSkillPlugin> requiredPlugins;

  const new({
    this.defaultProvider,
    this.defaultModel,
    this.defaultEffort,
    this.providerExecutables = const <String, String>{},
    this.providerOptions = const <String, Map<String, dynamic>>{},
    this.configuredProviders = const <String>{},
    this.stepsRunInContainer = false,
    this.requiredPlugins = const <String, RequiredSkillPlugin>{},
  });

  /// What an agent step runs with where nothing it is configured with says.
  StepLaunchDefaults get launchDefaults => (provider: defaultProvider, model: defaultModel, effort: defaultEffort);

  String? executableFor(String provider) => providerExecutables[provider];

  Map<String, dynamic> optionsFor(String provider) => providerOptions[provider] ?? const <String, dynamic>{};

  bool isProviderConfigured(String provider) {
    final normalized = provider.trim();
    if (normalized.isEmpty) return false;
    final configured = configuredProviders.isEmpty
        ? {
            if (defaultProvider != null && defaultProvider!.trim().isNotEmpty) defaultProvider!.trim(),
            ...providerExecutables.keys,
          }
        : configuredProviders;
    return configured.contains(normalized);
  }
}
