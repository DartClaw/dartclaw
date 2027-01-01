import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart' show DmAccessMode, GroupEntry, HarnessRegistration;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_slack/dartclaw_slack.dart' show SlackConfig;

import '../execution_policy_resolver.dart';
import '../runtime/provider_resolution.dart';
import 'channel_config_resolver.dart';

typedef _Binding = ({ChannelType channel, String path, GroupEntry row});

/// Reports exposure on enabled channels in channel, condition, then row order.
///
/// Pass the registrations from `declare` so their tool-policy limitations are
/// present. This evaluation changes neither config admission nor tool access.
List<String> channelExposureWarnings(DartclawConfig config, {Iterable<HarnessRegistration> registrations = const []}) {
  final channels = channelAllowlists(config).where((channel) => channel.enabled).toList();
  final bindings = <String, List<_Binding>>{};
  for (final channel in channels) {
    for (final (:path, :rows) in channel.lists) {
      for (final row in rows) {
        final agent = row.agent;
        if (agent != null) {
          (bindings[agent] ??= []).add((channel: channel.type, path: path, row: row));
        }
      }
    }
  }

  final agents = {for (final definition in config.agent.definitions) definition.id: definition};
  final placement = ExecutionPolicyResolver(config: config, availableContainerProfiles: const {});
  final defaultProviderId = ProviderIdentity.normalize(config.agent.provider);
  final declared = registrations.toList();
  final registeredProviders = collectRegisteredProviderEntries(declared);
  final warnings = <String>[];
  for (final channel in channels) {
    for (final (:path, :rows) in channel.lists) {
      for (final row in rows.where((row) => row.agent == null)) {
        warnings.add(
          'Channel exposure: $path row ${jsonEncode(row.id)} has no bound agent. '
          '${row.development ? 'Its turns run as the primary agent on owner memory.' : 'Chat is refused without development: true or a restricted container agent.'}',
        );
      }
    }

    for (final MapEntry(key: agent, value: rows) in bindings.entries) {
      // Report a shared agent once, at the first enabled channel that binds it.
      if (rows.first.channel != channel.type || rows.map((binding) => binding.row.domains).toSet().length < 2) {
        continue;
      }
      final names = rows.map((binding) => '${binding.path} row ${jsonEncode(binding.row.id)}').join(', ');
      warnings.add(
        'Channel exposure: agent ${jsonEncode(agent)} is bound to rows with different domains: $names. '
        'Its private memory can carry answers from one row to the other.',
      );
    }

    for (final (:path, :rows) in channel.lists) {
      for (final row in rows.where((row) => row.domains != null)) {
        final agent = agents[row.agent];
        if (agent == null) continue;
        final providerId = logicalAgentProviderId(agent, defaultProviderId);
        final target = resolveProviderTarget(config, providerId, registeredProviders: registeredProviders);
        final approval = codexGuardBypassApproval(target);
        final registration = registrationOwning(declared, providerId);
        final reasons = [
          if (placement.modeForAgent(agent) == ExecutionMode.host)
            'Chat is refused with host execution. Bind a restricted container agent.',
          if (approval != null) 'Codex approval: $approval, so the host guard does not mediate its tool calls in full.',
          if (registration?.toolPolicyWarnings.isNotEmpty ?? false)
            'For provider ${jsonEncode(providerId)}, the host guard mediates only part of its tool calls.',
        ];
        if (reasons.isNotEmpty) {
          warnings.add(
            'Channel exposure: agent ${jsonEncode(agent.id)} on $path row ${jsonEncode(row.id)}. ${reasons.join(' ')}',
          );
        }
      }
    }

    for (final (key, list) in [
      if (channel.dmAccess == DmAccessMode.open) ('dm_access', 'dm_allowlist'),
      if (channel.groupAccess == GroupAccessMode.open) ('group_access', 'group_allowlist'),
    ]) {
      warnings.add(
        'Channel exposure: channels.${channel.key}.$key: open admits anyone, but an unlisted conversation cannot chat '
        'without a $list row that has development: true or a restricted container agent.',
      );
    }

    if (channel.type == ChannelType.slack) {
      final slack = resolveChannelConfig<SlackConfig>(config, ChannelType.slack);
      if (slack.historyFeed.enabled) {
        for (final feedChannel in slack.historyFeed.channels) {
          if (slack.feedLabelsFor(feedChannel.id).values.isEmpty) {
            warnings.add(
              'Channel exposure: channels.slack.history_feed.channels ${jsonEncode(feedChannel.id)} has no domains. '
              'Its evidence records will be invisible to filtered readers.',
            );
          }
        }
      }
    }
  }
  return List.unmodifiable(warnings.map(_escapeLineControls));
}

final _lineControls = RegExp(r'[\x00-\x1f\x7f-\x9f\u2028\u2029]');

String _escapeLineControls(String warning) => warning.replaceAllMapped(
  _lineControls,
  (match) => '\\u${match[0]!.codeUnitAt(0).toRadixString(16).padLeft(4, '0')}',
);
