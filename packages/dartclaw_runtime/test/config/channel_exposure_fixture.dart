import 'dart:io';

import 'package:dartclaw_acp/dartclaw_acp.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import '../acp_section_fixture.dart';

AgentDefinition exposureAgent(String id, {String? provider, ExecutionMode? execution}) =>
    AgentDefinition(id: id, description: id, prompt: '', provider: provider, execution: execution);

Map<String, Object> exposureRow(String id, String agent, [List<String>? domains]) => {
  'id': id,
  'agent': agent,
  'domains': ?domains,
};

DartclawConfig exposedProviderConfig(DartclawConfig base, {bool allConditions = false}) => base.copyWith(
  container: const ContainerConfig(enabled: true),
  agent: AgentConfig(
    provider: 'claude',
    execution: ExecutionMode.host,
    definitions: [
      exposureAgent('a-host', execution: ExecutionMode.host),
      exposureAgent('a-never', provider: 'codex-never', execution: ExecutionMode.container),
      exposureAgent('a-unset', provider: 'codex-unset', execution: ExecutionMode.container),
      exposureAgent('a-acp', provider: 'acp-worker', execution: ExecutionMode.host),
      exposureAgent('a-safe', execution: ExecutionMode.container),
      exposureAgent('b-host', execution: ExecutionMode.host),
    ],
  ),
  providers: ProvidersConfig(
    entries: {
      ...base.providers.entries,
      'codex-never': ProviderEntry(
        executable: Platform.resolvedExecutable,
        options: const {'family': 'codex', 'approval': 'never', 'credentials_required': false},
      ),
      'codex-unset': ProviderEntry(
        executable: Platform.resolvedExecutable,
        options: const {'family': 'codex', 'credentials_required': false},
      ),
    },
  ),
  harness: acpHarnessConfig({
    'acp-worker': AcpAgentConfig(
      binary: Platform.resolvedExecutable,
      topology: AcpAgentTopology.direct,
      modelProvider: 'anthropic',
      verification: 'a0_1_goose_direct',
      requiresGuardMediation: false,
    ),
  }),
  channels: ChannelConfig(
    channelConfigs: {
      'slack': {
        'enabled': true,
        'group_access': allConditions ? 'open' : 'allowlist',
        if (allConditions) 'dm_allowlist': [exposureRow('U0MIX', 'a-host')],
        'group_allowlist': [
          if (allConditions) 'C0TEAM',
          exposureRow('C0HOST', 'a-host', ['eng']),
          exposureRow('C0NEVER', 'a-never', ['eng']),
          exposureRow('C0UNSET', 'a-unset', ['eng']),
          exposureRow('C0ACP', 'a-acp', ['eng']),
          exposureRow('C0SAFE', 'a-safe', ['eng']),
          exposureRow('C0PLAIN', 'b-host'),
        ],
      },
    },
  ),
);

DartclawConfig quietExposureConfig(DartclawConfig base) => base.copyWith(
  container: const ContainerConfig(enabled: true),
  agent: AgentConfig(
    provider: 'claude',
    execution: ExecutionMode.host,
    definitions: [exposureAgent('eng-helper', execution: ExecutionMode.container)],
  ),
  channels: const ChannelConfig(
    channelConfigs: {
      'slack': {
        'enabled': true,
        'group_access': 'allowlist',
        'dm_allowlist': ['U0ANA'],
        'group_allowlist': [
          {
            'id': 'C0ENG',
            'agent': 'eng-helper',
            'domains': ['eng'],
          },
        ],
      },
    },
  ),
);
