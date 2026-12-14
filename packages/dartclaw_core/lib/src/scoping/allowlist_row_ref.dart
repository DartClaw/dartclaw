import 'package:dartclaw_kernel/dartclaw_kernel.dart' show ChannelType;

/// Which allowlist admitted a conversation.
enum AllowlistKind { dm, group }

/// Trusted identity of the loaded row that admitted a channel turn.
final class AllowlistRowRef {
  /// Channel integration whose list admitted the turn.
  final ChannelType channelType;

  /// List in which [rowId] is scoped.
  final AllowlistKind kind;

  /// The configured row id, in its original spelling.
  final String rowId;

  const new(this.channelType, this.kind, this.rowId);

  /// The reader id used in persistence and audits.
  String get id => 'channel:${channelType.name}:${kind.name}:$rowId';

  /// Parses a channel reader id, keeping any colons in the row id.
  ///
  /// Throws [FormatException] for an invalid channel, kind, or row id.
  factory parse(String id) {
    final match = RegExp(r'^channel:([^:]+):([^:]+):([\s\S]+)$').firstMatch(id);
    final channel = ChannelType.values.asNameMap()[match?[1]];
    final kind = AllowlistKind.values.asNameMap()[match?[2]];
    if (channel == null || channel == ChannelType.web || kind == null) {
      throw FormatException('Invalid channel reader id', id);
    }
    return AllowlistRowRef(channel, kind, match![3]!);
  }

  @override
  bool operator ==(Object other) =>
      other is AllowlistRowRef && channelType == other.channelType && kind == other.kind && rowId == other.rowId;

  @override
  int get hashCode => Object.hash(channelType, kind, rowId);

  @override
  String toString() => id;
}
