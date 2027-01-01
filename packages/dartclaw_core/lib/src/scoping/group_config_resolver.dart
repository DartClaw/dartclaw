import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'allowlist_row_ref.dart';
import 'group_entry.dart';

/// The one lookup from a conversation to its loaded allowlist row, for
/// both allowlists: group rows keyed by `(ChannelType, groupId)` and DM rows
/// keyed by `(ChannelType, peerId)`.
class GroupConfigResolver {
  final Map<(ChannelType, String), GroupEntry> _groups;
  final Map<(ChannelType, String), GroupEntry> _dms;

  const new _(this._groups, this._dms);

  /// Builds a resolver from per-channel group rows and per-channel DM rows.
  factory fromChannelEntries(
    Map<ChannelType, List<GroupEntry>> groups, {
    Map<ChannelType, List<GroupEntry>> dms = const {},
  }) => GroupConfigResolver._(_index(groups), _index(dms));

  static Map<(ChannelType, String), GroupEntry> _index(Map<ChannelType, List<GroupEntry>> entries) => {
    for (final MapEntry(:key, :value) in entries.entries)
      for (final entry in value) (key, entry.id): entry,
  };

  /// Returns the group row or null if no loaded row matches.
  GroupEntry? resolve(ChannelType channelType, String groupId) => _groups[(channelType, groupId)];

  /// Returns the DM row or null if no loaded row matches.
  GroupEntry? resolveDm(ChannelType channelType, String peerId) => _dms[(channelType, peerId)];

  /// Drops a removed development row; adding its ID at runtime cannot restore its settings.
  void revokeDmDevelopment(ChannelType channelType, String peerId) {
    final key = (channelType, peerId);
    if (_dms[key]?.development == true) _dms.remove(key);
  }

  /// Loads the development row an administrator approved for a newly paired DM peer.
  void grantDmDevelopment(ChannelType channelType, String peerId) =>
      _dms[(channelType, peerId)] = GroupEntry(id: peerId, development: true);

  /// Whether any loaded row has a domain restriction, including an empty set.
  bool get hasRowsWithDomains =>
      _groups.values.any((row) => row.domains != null) || _dms.values.any((row) => row.domains != null);

  /// Resolves the trusted reference against the loaded rows.
  GroupEntry? rowFor(AllowlistRowRef ref) => switch (ref.kind) {
    AllowlistKind.dm => resolveDm(ref.channelType, ref.rowId),
    AllowlistKind.group => resolve(ref.channelType, ref.rowId),
  };

  /// Returns the row owning a conversation: the group row when [groupId] is
  /// given, else the DM row for [peerId].
  GroupEntry? resolveRow(ChannelType channelType, {String? groupId, String? peerId}) {
    if (groupId != null) return resolve(channelType, groupId);
    if (peerId != null) return resolveDm(channelType, peerId);
    return null;
  }

  /// Normalizes a config-file channel key (e.g. `'google_chat'`) to the
  /// matching [ChannelType], or null if not recognized.
  ///
  /// Handles the `google_chat` vs `googlechat` discrepancy by stripping
  /// underscores before comparison.
  static ChannelType? normalizeConfigKey(String configKey) {
    final normalized = configKey.replaceAll('_', '').toLowerCase();
    for (final type in ChannelType.values) {
      if (type.name.toLowerCase() == normalized) return type;
    }
    return null;
  }
}
