import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'acp_config.dart';

/// Parsed ACP registrations, cached per [DartclawConfig] instance.
///
/// The section is parsed once per config and every parse warning is appended to
/// that config's own load-warning sink, so a message reaches `config.warnings`
/// and stays reload-blocking exactly as it did when the parse ran inside
/// `DartclawConfig.load`. A second read neither re-parses nor duplicates a
/// warning.
///
/// Takes the whole config because `credential:` resolves against
/// `config.credentials`; that is safe because this runs after construction.
final _parsed = Expando<AcpConfig>('acpConfig');

/// The `harness.acp` registrations declared by [config].
///
/// Every production load path must call this — see
/// `HarnessConfig.assertSectionsHandled`. A config with no `harness.acp` key
/// parses to an empty [AcpConfig] and warns about nothing.
AcpConfig acpConfigFor(DartclawConfig config) {
  final cached = _parsed[config];
  if (cached != null) return cached;
  final parsed = config.parseWithLoadWarnings(
    (warns) => _parseAcpConfig(config.harness.sections['acp'], config.credentials, warns),
  );
  _parsed[config] = parsed;
  return parsed;
}

AcpConfig _parseAcpConfig(Map<String, dynamic>? acpMap, CredentialsConfig credentials, List<String> warns) {
  const defaults = AcpConfig.defaults();
  if (acpMap == null) return defaults;
  final agentsMap = readMap('agents', acpMap, warns);
  if (agentsMap == null) return defaults;

  final agents = <String, AcpAgentConfig>{};
  for (final entry in agentsMap.entries) {
    final rawAgentId = entry.key.toString();
    if (rawAgentId.trim().isEmpty) {
      warns.add('ACP provider ID must not be empty — skipping');
      continue;
    }
    final agentId = ProviderIdentity.normalize(rawAgentId);
    if (agents.containsKey(agentId)) {
      warns.add(
        'harness.acp.agents.$rawAgentId collides with another provider after normalization to "$agentId" — skipping',
      );
      continue;
    }
    final value = entry.value;
    if (value is! Map) {
      warns.add('Invalid type for harness.acp.agents.$agentId: "${value.runtimeType}" — skipping');
      continue;
    }
    final map = Map<String, dynamic>.from(value);
    final binary = readString('binary', map, warns)?.trim();
    if (binary == null || binary.isEmpty) {
      warns.add('harness.acp.agents.$agentId missing "binary" — skipping');
      continue;
    }

    final args = readStringList('args', map, warns, defaultValue: const <String>[]) ?? const <String>[];
    agents[agentId] = AcpAgentConfig(
      binary: binary,
      args: List<String>.unmodifiable(args),
      runsUnguardedOnHost: readBool('runs_unguarded_on_host', map, warns) ?? false,
      credential: _parseAcpCredentialReference(agentId, readString('credential', map, warns), credentials, warns),
    );
  }

  return AcpConfig(agents: agents);
}

/// The `credentials.<name>` entry [raw] names, or `null` when it names nothing
/// presentable — in which case the ACP agent spawns with no DartClaw-managed
/// credential and a warning says so.
///
/// Only an API-key entry carrying a `${VAR}` reference can be presented: the
/// injection is by environment variable name, and a subscription credential is
/// never forwarded to a third-party client. Dropping an unusable reference here
/// keeps the parsed config an honest record of what a spawn will carry.
String? _parseAcpCredentialReference(String agentId, String? raw, CredentialsConfig credentials, List<String> warns) {
  if (raw == null) return null;
  const path = 'harness.acp.agents';
  final name = raw.trim();
  if (name.isEmpty) {
    warns.add('Invalid $path.$agentId.credential: must name a credentials entry — presenting no credential');
    return null;
  }
  final entry = credentials[name];
  final problem = switch (entry) {
    null => 'is not a configured credentials entry',
    CredentialEntry(isApiKeyCredential: false) => 'is not an api_key credential',
    CredentialEntry(isPresent: false) => 'resolves to an empty value',
    CredentialEntry(envVars: final envVars) when envVars.isEmpty =>
      'is a literal value with no environment variable name to present it under',
    _ => null,
  };
  if (problem == null) return name;
  warns.add('$path.$agentId.credential "$name" $problem — presenting no credential');
  return null;
}
