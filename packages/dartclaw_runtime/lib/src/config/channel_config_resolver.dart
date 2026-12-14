import 'package:dartclaw_core/dartclaw_core.dart' show DmAccessMode, GroupEntry;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_signal/dartclaw_signal.dart';
import 'package:dartclaw_slack/dartclaw_slack.dart';
import 'package:dartclaw_whatsapp/dartclaw_whatsapp.dart';

/// Typed channel configs parsed off a given [DartclawConfig], keyed by instance.
///
/// Resolution stays lazy per config because `resolveChannelConfig` must work on
/// any [DartclawConfig], including instances `loadDartclawConfig` never produced
/// - `copyWith` results and test fixtures among them.
final Expando<Map<ChannelType, Object>> _channelConfigCache = Expando('channelConfigCache');

/// Returns [config]'s channel-specific config of type [T] for [channelType].
///
/// The section is parsed once per [config] instance, so its parse warnings
/// reach [DartclawConfig.warnings] exactly once.
///
/// Throws [ArgumentError] when [channelType] has no config section, or when the
/// resolved config is not assignable to [T].
T resolveChannelConfig<T>(DartclawConfig config, ChannelType channelType) {
  if (channelType == ChannelType.web) {
    throw ArgumentError('No channel config is defined for ${channelType.name}.');
  }

  final cache = _channelConfigCache[config] ??= <ChannelType, Object>{};
  final resolved = cache.putIfAbsent(channelType, () => _parseChannelConfig(config, channelType));
  if (resolved is! T) {
    throw ArgumentError('Channel ${channelType.name} expects ${resolved.runtimeType}, which is not assignable to $T.');
  }
  return resolved as T;
}

/// Every channel that has a config section — every [ChannelType] but
/// [ChannelType.web], derived so a new channel cannot be left unprimed.
Iterable<ChannelType> get channelConfigTypes => ChannelType.values.where((type) => type != ChannelType.web);

Object _parseChannelConfig(DartclawConfig config, ChannelType channelType) {
  Map<String, dynamic> section(String key) => config.channels.channelConfigs[key] ?? const <String, dynamic>{};

  return config.parseWithLoadWarnings<Object>(
    (warns) => switch (channelType) {
      ChannelType.googlechat => GoogleChatConfig.fromYaml(section('google_chat'), warns),
      ChannelType.signal => SignalConfig.fromYaml(section('signal'), warns),
      ChannelType.slack => SlackConfig.fromYaml(section('slack'), warns),
      ChannelType.whatsapp => WhatsAppConfig.fromYaml(section('whatsapp'), warns),
      ChannelType.web => throw ArgumentError('No channel config is defined for ${channelType.name}.'),
    },
  );
}

/// Whether any channel section resolves to `enabled: true`.
bool anyChannelEnabled(DartclawConfig config) => enabledChannelTypes(config).isNotEmpty;

/// The channel types whose section resolves to `enabled: true`, in [ChannelType] order.
Iterable<ChannelType> enabledChannelTypes(DartclawConfig config) =>
    channelAllowlists(config).where((channel) => channel.enabled).map((channel) => channel.type);

// These rows remain available for config admission even when the channel is disabled.
final class ChannelAllowlists(
  final ChannelType type,
  final String key,
  final bool enabled,
  final DmAccessMode dmAccess,
  final GroupAccessMode groupAccess,
  final List<GroupEntry> dmRows,
  final List<GroupEntry> groupRows,
) {
  String get groupPath => 'channels.$key.group_allowlist';

  List<({String path, List<GroupEntry> rows})> get lists => [
    (path: 'channels.$key.dm_allowlist', rows: dmRows),
    (path: groupPath, rows: groupRows),
  ];
}

Iterable<ChannelAllowlists> channelAllowlists(DartclawConfig config) sync* {
  for (final type in channelConfigTypes) {
    final (key, enabled, dmAccess, groupAccess, dmRows, groupRows) = switch (resolveChannelConfig<Object>(
      config,
      type,
    )) {
      GoogleChatConfig(
        :final enabled,
        :final dmAccess,
        :final groupAccess,
        :final dmAllowlist,
        :final groupAllowlist,
      ) =>
        ('google_chat', enabled, dmAccess, groupAccess, dmAllowlist, groupAllowlist),
      SignalConfig(:final enabled, :final dmAccess, :final groupAccess, :final dmAllowlist, :final groupAllowlist) => (
        'signal',
        enabled,
        dmAccess,
        groupAccess,
        dmAllowlist,
        groupAllowlist,
      ),
      SlackConfig(:final enabled, :final dmAccess, :final groupAccess, :final dmAllowlist, :final groupAllowlist) => (
        'slack',
        enabled,
        dmAccess,
        groupAccess,
        dmAllowlist,
        groupAllowlist,
      ),
      WhatsAppConfig(:final enabled, :final dmAccess, :final groupAccess, :final dmAllowlist, :final groupAllowlist) =>
        ('whatsapp', enabled, dmAccess, groupAccess, dmAllowlist, groupAllowlist),
      final other => throw StateError('Unexpected channel config ${other.runtimeType}'),
    };
    yield ChannelAllowlists(type, key, enabled, dmAccess, groupAccess, dmRows, groupRows);
  }
}
