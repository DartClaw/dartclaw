import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show GroupEntry;

import 'channel_config_resolver.dart';
import 'github_config_refusal.dart';
import 'slack_config_refusal.dart';

/// Loads config and parses every channel section.
///
/// Channel sections parse lazily per config instance, so a production load that
/// skipped this would drop channel parse warnings from [DartclawConfig.warnings]
/// and stop them blocking a hot reload. Every production load goes through here;
/// `DartclawConfig.load` is called nowhere else outside tests.
///
/// Throws [FormatException] when an allowlist row binds an agent that
/// `agent.agents` does not declare: a warning would leave that peer silently on
/// the primary lane, the opposite of what the binding was written for. Rows
/// with domains require a bound agent and token authentication. An
/// enabled Slack section the adapter cannot run (`refuseUnusableSlackConfig`)
/// and an enabled GitHub section that names no workflow to start
/// (`refuseUnusableGitHubConfig`) are refused the same way.
DartclawConfig loadDartclawConfig({
  String? configPath,
  Map<String, String>? cliOverrides,
  Map<String, String>? env,
  String? Function(String path)? fileReader,
  bool resolveStoredCredentials = true,
}) {
  final config = DartclawConfig.load(
    configPath: configPath,
    cliOverrides: cliOverrides,
    env: env,
    fileReader: fileReader,
    resolveStoredCredentials: resolveStoredCredentials,
  );
  _validateAllowlistReaders(config, channelAllowlists(config).toList());
  refuseUnusableSlackConfig(config, storedCredentialsResolved: resolveStoredCredentials);
  refuseUnusableGitHubConfig(config);
  return config;
}

void _validateAllowlistReaders(DartclawConfig config, List<ChannelAllowlists> channels) {
  final declared = {for (final definition in config.agent.definitions) definition.id};
  for (final channel in channels) {
    for (final (:path, :rows) in channel.lists) {
      for (final GroupEntry(:id, :agent, :domains) in rows) {
        if (domains != null) {
          if (agent == null) {
            throw FormatException('$path: row "$id" declares domains and requires a bound agent.');
          }
          if (config.gateway.authMode != 'token') {
            throw FormatException('$path: row "$id" declares domains and requires gateway.auth_mode: token.');
          }
        }
        if (agent == null || declared.contains(agent)) continue;
        final known = declared.isEmpty ? 'none' : (declared.toList()..sort()).join(', ');
        throw FormatException(
          '$path: row "$id" binds agent "$agent", which agent.agents does not declare. '
          'Declared agents: $known.',
        );
      }
    }
  }
}
