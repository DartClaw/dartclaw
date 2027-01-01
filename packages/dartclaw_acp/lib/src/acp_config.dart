import 'package:collection/collection.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

const _acpAgentsEquality = MapEquality<String, AcpAgentConfig>();
const _stringListEquality = ListEquality<String>();

/// ACP agent registration section.
class AcpConfig {
  /// Registered ACP agents keyed by provider ID.
  final Map<String, AcpAgentConfig> agents;

  /// Creates an ACP registration section.
  const new({this.agents = const {}});

  /// Default ACP registration section.
  const new defaults() : this();

  /// Returns the ACP agent registration for [providerId], if configured.
  AcpAgentConfig? operator [](String providerId) {
    if (providerId.trim().isEmpty) return null;
    final normalized = ProviderIdentity.normalize(providerId);
    AcpAgentConfig? match;
    for (final entry in agents.entries) {
      if (entry.key.trim().isEmpty) continue;
      if (ProviderIdentity.normalize(entry.key) != normalized) continue;
      if (match != null) {
        throw StateError('Configured ACP provider IDs collide after normalization to "$normalized"');
      }
      match = entry.value;
    }
    return match;
  }

  /// Whether no ACP agents are registered.
  bool get isEmpty => agents.isEmpty;

  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is AcpConfig && _acpAgentsEquality.equals(agents, other.agents);

  @override
  int get hashCode => _acpAgentsEquality.hash(agents);

  @override
  String toString() => 'AcpConfig(agents: $agents)';
}

/// Immutable config for one ACP agent registration.
class AcpAgentConfig {
  /// ACP agent binary path or executable name.
  final String binary;

  /// Arguments passed to the ACP agent binary.
  final List<String> args;

  /// Whether the operator accepts that this agent runs on the host outside
  /// DartClaw's guards and containers. `AcpHarnessRegistrar` refuses startup
  /// without it.
  final bool runsUnguardedOnHost;

  /// Name of the `credentials.<name>` API-key entry presented to this agent, or
  /// `null` when the agent authenticates itself.
  ///
  /// The only path by which a DartClaw-managed credential reaches an ACP spawn:
  /// nothing is presented implicitly, and a subscription credential is never
  /// presented at all.
  final String? credential;

  /// Creates an ACP agent registration.
  const new({required this.binary, this.args = const [], this.runsUnguardedOnHost = false, this.credential});

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpAgentConfig &&
          binary == other.binary &&
          _stringListEquality.equals(args, other.args) &&
          runsUnguardedOnHost == other.runsUnguardedOnHost &&
          credential == other.credential;

  @override
  int get hashCode => Object.hash(binary, _stringListEquality.hash(args), runsUnguardedOnHost, credential);

  @override
  String toString() =>
      'AcpAgentConfig(binary: $binary, args: $args, runsUnguardedOnHost: $runsUnguardedOnHost, '
      'credential: $credential)';
}
