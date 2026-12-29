import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show RequiredSkillPlugin, SkillPluginRemedies, WorkflowSkillPreflightConfig;

import '../execution_policy_resolver.dart';
import '../generated/plugin_skills.g.dart';
import '../version.dart';
import 'provider_resolution.dart';

/// The plugin that carries the `dartclaw:` skills, which run only at this
/// binary's version: a skill and the engine that starts it share one contract.
///
/// An update removes the marketplace first, because Codex refuses to add a
/// marketplace name again from another source.
const _dartclawPlugin = RequiredSkillPlugin(
  pluginId: 'dartclaw@dartclaw',
  version: dartclawVersion,
  skills: dartclawPluginSkills,
  remediesByFamily: {
    ProviderIdentity.claude: SkillPluginRemedies(
      install: _claudeInstall,
      // Removing a marketplace uninstalls its plugins.
      update: 'claude plugin marketplace remove dartclaw && $_claudeInstall',
      enable: 'claude plugin enable dartclaw@dartclaw',
      unhide: 'Set inherit_user_settings: true on the provider',
    ),
    ProviderIdentity.codex: SkillPluginRemedies(
      install: _codexInstall,
      update: 'codex plugin remove dartclaw@dartclaw && codex plugin marketplace remove dartclaw && $_codexInstall',
      // Codex has no enable command; adding an installed plugin enables it.
      enable: 'codex plugin add dartclaw@dartclaw',
      unhide: 'Set use_system_codex_home: true on the provider',
    ),
  },
);

const _marketplace = 'DartClaw/dartclaw@v$dartclawVersion';
const _claudeInstall = 'claude plugin marketplace add $_marketplace && claude plugin install dartclaw@dartclaw';
const _codexInstall = 'codex plugin marketplace add $_marketplace && codex plugin add dartclaw@dartclaw';

WorkflowSkillPreflightConfig buildWorkflowSkillPreflightConfig(DartclawConfig config) {
  final providers = <String>{config.agent.provider, ...config.providers.entries.keys};
  final targets = {for (final providerId in providers) providerId: resolveProviderTarget(config, providerId)};
  return WorkflowSkillPreflightConfig(
    defaultProvider: config.agent.provider,
    defaultModel: config.agent.model,
    defaultEffort: config.agent.effort,
    configuredProviders: providers,
    providerExecutables: {for (final entry in targets.entries) entry.key: entry.value.executable},
    providerOptions: {for (final entry in targets.entries) entry.key: entry.value.options},
    stepsRunInContainer: _workflowStepsRunInContainer(config),
    requiredPlugins: const {'dartclaw': _dartclawPlugin},
  );
}

/// Workflow steps are tasks without a declared profile, so they take the task
/// lane's placement. Every profile counts as available: an enabled config
/// whose runtime cannot run containers is refused at startup instead of
/// falling back to the host.
bool _workflowStepsRunInContainer(DartclawConfig config) {
  try {
    return ExecutionPolicyResolver(
      config: config,
      availableContainerProfiles: containerSecurityProfiles,
    ).resolveForTask().isContainer;
  } on ExecutionPolicyException {
    // Dispatch refuses every step with this same error.
    return false;
  }
}
