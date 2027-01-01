import 'package:dartclaw_acp/dartclaw_acp.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/config/channel_exposure_warnings.dart';
import 'package:test/test.dart';

import 'channel_exposure_fixture.dart';

void main() {
  test('Slack evidence warnings follow the channel access warnings in configured feed order', () {
    DartclawConfig config(bool feed) => quietExposureConfig(const DartclawConfig()).copyWith(
      channels: ChannelConfig(
        channelConfigs: {
          'slack': {
            'enabled': true,
            'group_allowlist': [
              'C0TEAM',
              for (final id in ['C0ENG', 'C0OPS', 'C0GEN'])
                {
                  'id': id,
                  'agent': 'eng-helper',
                  'domains': ['eng'],
                },
            ],
            'history_feed': {
              'enabled': feed,
              'channels': [
                'C0ENG',
                {
                  'id': 'C0OPS',
                  'domains': ['ops'],
                },
                {'id': 'C0GEN', 'domains': <String>[]},
                'C0RND',
              ],
            },
          },
        },
      ),
    );

    expect(channelExposureWarnings(config(true)), [
      contains('channels.slack.group_allowlist row "C0TEAM" has no bound agent'),
      'Channel exposure: channels.slack.history_feed.channels "C0GEN" has no domains. '
          'Its evidence records will be invisible to filtered readers.',
      'Channel exposure: channels.slack.history_feed.channels "C0RND" has no domains. '
          'Its evidence records will be invisible to filtered readers.',
    ]);
    expect(channelExposureWarnings(config(false)), [
      contains('channels.slack.group_allowlist row "C0TEAM" has no bound agent'),
    ]);
  });

  test('reports unbound DM and group rows on enabled channels', () {
    final config = quietExposureConfig(const DartclawConfig()).copyWith(
      channels: const ChannelConfig(
        channelConfigs: {
          'slack': {
            'enabled': true,
            'group_access': 'allowlist',
            'group_allowlist': [
              'C0TEAM',
              {
                'id': 'C0ENG',
                'agent': 'eng-helper',
                'domains': ['eng'],
              },
            ],
            'dm_allowlist': [
              'U0ANA',
              {'id': 'U0DEV', 'development': true},
              {
                'id': 'U0BOUND',
                'agent': 'eng-helper',
                'domains': ['eng'],
              },
            ],
          },
          'signal': {
            'enabled': false,
            'dm_access': 'open',
            'dm_allowlist': ['+46700000001'],
            'group_allowlist': ['grp-1'],
          },
        },
      ),
    );

    expect(channelExposureWarnings(config), [
      allOf(contains('channels.slack.dm_allowlist'), contains('U0ANA'), contains('Chat is refused')),
      allOf(contains('channels.slack.dm_allowlist'), contains('U0DEV'), contains('primary agent on owner memory')),
      allOf(contains('channels.slack.group_allowlist'), contains('C0TEAM'), contains('Chat is refused')),
    ]);
  });

  test('mixed domain sets carry private memory across enabled channels and allowlists', () {
    final config = DartclawConfig(
      container: const ContainerConfig(enabled: true),
      agent: AgentConfig(
        definitions: [
          for (final id in ['eng-helper', 'ops-helper', 'mixed', 'empty-mixed']) exposureAgent(id),
        ],
      ),
      channels: const ChannelConfig(
        channelConfigs: {
          'signal': {
            'enabled': true,
            'dm_allowlist': [
              {
                'id': '+46700000001',
                'agent': 'eng-helper',
                'domains': ['sales'],
              },
            ],
          },
          'slack': {
            'enabled': true,
            'group_allowlist': [
              {
                'id': 'C0ENG',
                'agent': 'eng-helper',
                'domains': ['eng'],
              },
              {
                'id': 'C0OPS',
                'agent': 'ops-helper',
                'domains': [' Fin ', 'ops'],
              },
              {
                'id': 'C0MIX',
                'agent': 'mixed',
                'domains': ['eng'],
              },
              {'id': 'C0EMPTY', 'agent': 'empty-mixed', 'domains': <String>[]},
            ],
            'dm_allowlist': [
              {'id': 'U0MIX', 'agent': 'mixed'},
              {'id': 'U0EMPTY', 'agent': 'empty-mixed'},
            ],
          },
          'whatsapp': {
            'enabled': true,
            'group_allowlist': [
              {
                'id': 'ops@g.us',
                'agent': 'ops-helper',
                'domains': ['OPS', 'fin', 'fin'],
              },
            ],
          },
        },
      ),
    );

    final warnings = channelExposureWarnings(config);
    expect(warnings, [
      allOf(
        contains('"eng-helper"'),
        contains('channels.signal.dm_allowlist row "+46700000001"'),
        contains('channels.slack.group_allowlist row "C0ENG"'),
        contains('private memory can carry answers'),
      ),
      allOf(contains('"mixed"'), contains('row "U0MIX"'), contains('row "C0MIX"')),
      allOf(contains('"empty-mixed"'), contains('row "U0EMPTY"'), contains('row "C0EMPTY"')),
    ]);
    expect(channelExposureWarnings(config), warnings);
  });

  test('filtered agent warnings name the effective placement and partial provider mediation', () {
    final config = exposedProviderConfig(const DartclawConfig());
    final registrations = [const AcpHarnessRegistrar().declare(config)];
    const fileRead = 'Chat is refused with host execution';
    const bypass = 'host guard does not mediate its tool calls';

    expect(channelExposureWarnings(config, registrations: registrations), [
      allOf(contains('"a-host"'), contains('row "C0HOST"'), contains('host execution'), contains(fileRead)),
      allOf(
        contains('"a-never"'),
        contains('row "C0NEVER"'),
        contains('Codex approval: never'),
        contains(bypass),
        isNot(contains(fileRead)),
      ),
      allOf(
        contains('"a-unset"'),
        contains('row "C0UNSET"'),
        contains('Codex approval: not explicitly set'),
        contains(bypass),
        isNot(contains(fileRead)),
      ),
      allOf(
        contains('"a-acp"'),
        contains('row "C0ACP"'),
        contains(fileRead),
        contains('host guard mediates only part'),
      ),
    ]);
  });

  test('partial Codex interception is reported as incomplete mediation', () {
    final config = exposedProviderConfig(const DartclawConfig());
    final codex = config.providers.entries['codex-never']!;
    final partial = config.copyWith(
      providers: ProvidersConfig(
        entries: {
          ...config.providers.entries,
          'codex-never': codex.copyWith(options: {...codex.options, 'approval': 'unless-allow-listed'}),
        },
      ),
    );

    final warning = channelExposureWarnings(partial).singleWhere((warning) => warning.contains('row "C0NEVER"'));
    expect(
      warning,
      contains('Codex approval: unless-allow-listed, so the host guard does not mediate its tool calls in full.'),
    );
  });

  test('a blank agent provider reports the normalized default provider posture', () {
    final config = exposedProviderConfig(const DartclawConfig()).copyWith(
      agent: AgentConfig(
        provider: ' CODEX-NEVER ',
        definitions: [exposureAgent('a-safe', provider: ' ', execution: ExecutionMode.container)],
      ),
      channels: ChannelConfig(
        channelConfigs: {
          'slack': {
            'enabled': true,
            'group_allowlist': [
              exposureRow('C0SAFE', 'a-safe', ['eng']),
            ],
          },
        },
      ),
    );

    expect(channelExposureWarnings(config), [
      'Channel exposure: agent "a-safe" on channels.slack.group_allowlist row "C0SAFE". '
          'Codex approval: never, so the host guard does not mediate its tool calls in full.',
    ]);
  });

  test('every open access mode reports that unlisted senders cannot chat', () {
    final config = DartclawConfig(
      container: const ContainerConfig(enabled: true),
      agent: AgentConfig(definitions: [exposureAgent('eng-helper'), exposureAgent('sales-helper')]),
      channels: const ChannelConfig(
        channelConfigs: {
          'slack': {
            'enabled': true,
            'group_access': 'open',
            'group_allowlist': [
              {
                'id': 'C0ENG',
                'agent': 'eng-helper',
                'domains': ['eng'],
              },
            ],
          },
          'signal': {
            'enabled': true,
            'dm_access': 'open',
            'dm_allowlist': [
              {
                'id': '+46700000001',
                'agent': 'sales-helper',
                'domains': ['sales'],
              },
            ],
          },
          'whatsapp': {'enabled': true, 'group_access': 'open'},
          'google_chat': {
            'enabled': true,
            'dm_access': 'pairing',
            'dm_allowlist': [
              {
                'id': 'users/7',
                'agent': 'eng-helper',
                'domains': ['eng'],
              },
            ],
          },
        },
      ),
    );

    const ownerRead = 'an unlisted conversation cannot chat';
    expect(channelExposureWarnings(config), [
      allOf(contains('channels.whatsapp.group_access: open'), contains(ownerRead)),
      allOf(contains('channels.signal.dm_access: open'), contains(ownerRead)),
      allOf(contains('channels.slack.group_access: open'), contains(ownerRead)),
    ]);
  });

  test('safe and disabled configurations have no exposure warnings', () {
    expect(channelExposureWarnings(quietExposureConfig(const DartclawConfig())), isEmpty);
    expect(channelExposureWarnings(const DartclawConfig()), isEmpty);
  });
}
