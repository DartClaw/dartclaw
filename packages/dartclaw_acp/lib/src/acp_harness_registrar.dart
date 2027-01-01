import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show HarnessFactory, HarnessRegistrar, HarnessRegistration;
import 'package:logging/logging.dart';

import 'acp_config.dart';
import 'acp_config_parser.dart';
import 'acp_harness_registration.dart';
import 'acp_reverse_call_handlers.dart';

final _log = Logger('AcpHarnessRegistrar');

/// Contributes the configured `harness.acp.agents` registrations to a runtime.
///
/// This is the only production seam by which ACP reaches a runtime: the runtime
/// package names neither this type nor anything else in `dartclaw_acp`, so a
/// deployment that does not compose this registrar registers no ACP provider,
/// emits no ACP diagnostic, and carries none of ACP's supply chain.
///
/// Two postures ride on this class and are enforced here rather than at the
/// harness:
///
/// - **Host-only, acknowledged.** Nothing DartClaw owns confines an ACP agent,
///   so both [declare] and [activate] refuse the whole assembly when any
///   registration lacks `runs_unguarded_on_host: true`.
/// - **Credential isolation.** [HarnessRegistration.credentialOverlayFor]
///   presents only the API key the registration's own `credential:` names, so
///   no lane can resolve an ACP binary and then overlay a DartClaw-managed
///   provider credential onto it.
final class AcpHarnessRegistrar implements HarnessRegistrar {
  static const _builtInProviderIds = {'claude', 'codex'};
  static const _supportedProviderIds = {'goose', 'vibe'};

  /// Creates a registrar, optionally reporting reverse-call decisions to
  /// [reverseCallAudit] instead of this package's own `fine` log.
  const new({AcpReverseCallAuditSink? reverseCallAudit}) : _reverseCallAudit = reverseCallAudit;

  final AcpReverseCallAuditSink? _reverseCallAudit;

  @override
  void primeConfigSections(DartclawConfig config) => acpConfigFor(config);

  @override
  HarnessRegistration declare(DartclawConfig config) {
    final agents = _normalizedAgents(config);
    return _registration(
      config: config,
      entries: {
        for (final entry in agents.entries)
          entry.key: ProviderEntry(
            executable: entry.value.binary,
            poolSize: config.providers[entry.key]?.poolSize ?? 0,
            options: const {'credentials_required': false},
          ),
      },
      toolPolicyWarnings: agents.isEmpty
          ? const []
          : const [
              'Tool-restricted agent or job turns are configured for an ACP harness – host tool-policy enforcement '
                  'covers only guard-evaluated reverse calls and permission requests',
            ],
    );
  }

  @override
  Future<HarnessRegistration> activate(DartclawConfig config, HarnessFactory factory) async {
    final agents = _normalizedAgents(config);
    final startable = <String>{};
    for (final MapEntry(key: providerId, value: agent) in agents.entries) {
      if (!await _canStart(providerId, agent)) continue;
      startable.add(providerId);
      factory.registerAcpAgent(providerId, agent, reverseCallAudit: _reverseCallAudit ?? _logReverseCall);
    }
    return _registration(
      config: config,
      entries: {
        for (final entry in agents.entries)
          entry.key: ProviderEntry(
            executable: entry.value.binary,
            poolSize: startable.contains(entry.key) ? config.providers[entry.key]?.poolSize ?? 0 : 0,
            options: const {'credentials_required': false},
          ),
      },
    );
  }

  HarnessRegistration _registration({
    required DartclawConfig config,
    required Map<String, ProviderEntry> entries,
    List<String> toolPolicyWarnings = const [],
  }) {
    // Resolves through `AcpConfig.operator []` rather than the normalized map,
    // so a post-normalization collision raises instead of silently answering
    // for one of the two colliding agents.
    final acp = acpConfigFor(config);
    return HarnessRegistration(
      providerEntries: entries,
      credentialOverlayFor: (providerId, environment) =>
          overlayAcpCredential(environment: environment, credentials: config.credentials, agent: acp[providerId]),
      toolPolicyWarnings: toolPolicyWarnings,
    );
  }

  /// The admissible registrations keyed by canonical provider identity.
  ///
  /// Raises rather than picking a winner when two configured ids normalize to
  /// the same identity, and when any registration claims a built-in id or lacks
  /// the host acknowledgement.
  Map<String, AcpAgentConfig> _normalizedAgents(DartclawConfig config) {
    final agents = ProviderIdentity.normalizeKeys(acpConfigFor(config).agents, subject: 'Configured ACP provider IDs');
    final reserved = agents.keys.where(_builtInProviderIds.contains).toList(growable: false);
    if (reserved.isNotEmpty) {
      throw StateError(
        reserved.map((providerId) => 'Invalid harness.acp.agents.$providerId: provider ID is built in').join('\n'),
      );
    }
    final unacknowledged = agents.keys.where((providerId) => !agents[providerId]!.runsUnguardedOnHost);
    if (unacknowledged.isNotEmpty) {
      throw StateError(unacknowledged.map(_unacknowledgedMessage).join('\n'));
    }
    return agents;
  }

  static String _unacknowledgedMessage(String providerId) {
    final path = 'harness.acp.agents.$providerId';
    return 'Refusing to start ACP agent "$providerId": $path.runs_unguarded_on_host is not true. '
        '"$providerId" runs directly on this host as the user running DartClaw. It can read or write any file that '
        'user can, run any command and use the network. No container confines it, and DartClaw guards check only the '
        'file and permission requests it chooses to send to DartClaw. To accept this, set '
        '$path.runs_unguarded_on_host: true. Otherwise remove $path.';
  }

  /// Whether [agent] is a supported target whose binary answers `--version`.
  ///
  /// An agent that cannot start is left unregistered, so an uninstalled
  /// optional agent does not stop the others.
  static Future<bool> _canStart(String providerId, AcpAgentConfig agent) async {
    if (!_supportedProviderIds.contains(providerId)) {
      _log.warning(
        'ACP agent "$providerId" is unavailable: supported harness.acp.agents IDs are '
        '${_supportedProviderIds.join(' and ')}',
      );
      return false;
    }
    try {
      if ((await Process.run(agent.binary, const ['--version'])).exitCode == 0) return true;
    } on ProcessException {
      // Reported below with the non-zero exit.
    }
    _log.warning('ACP agent "$providerId" is unavailable: "${agent.binary} --version" did not succeed');
    return false;
  }

  static void _logReverseCall(AcpReverseCallAuditEvent event) {
    _log.fine(
      'ACP reverse-call raw=${event.rawProviderToolName}'
      '${event.canonicalToolName == null ? '' : ' canonical=${event.canonicalToolName}'}',
    );
  }
}

/// The spawn environment an ACP registration presents, given [environment].
///
/// `credential:` is the one injection path, and it can only carry an API-key
/// entry whose YAML captured a `${VAR}` reference to present it under. Config
/// load warns about every other shape and drops the reference, so this then
/// overlays nothing.
Map<String, String> overlayAcpCredential({
  required Map<String, String> environment,
  required CredentialsConfig credentials,
  required AcpAgentConfig? agent,
}) {
  final name = agent?.credential;
  if (name == null) return environment;
  final entry = credentials[name];
  if (entry == null || !entry.isApiKeyCredential || !entry.isPresent) return environment;
  for (final envVar in entry.envVars) {
    environment[envVar] = entry.apiKey;
  }
  return environment;
}
