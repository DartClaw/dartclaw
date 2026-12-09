import 'package:dartclaw_kernel/dartclaw_kernel.dart' show ChannelType;

/// Surface names a task or run can be started from besides a chat channel.
const _nonChannelSurfaces = {'cron', 'github', 'cli', 'api', 'mcp', 'unknown'};

final _channelSurfaces = {for (final type in ChannelType.values) type.name};

/// Where a task or workflow run was started, set by the host once at creation and never changed.
///
/// [surface] is a [ChannelType] name for a chat or web-chat start, otherwise one of `cron`, `github`, `cli`, `api`,
/// `mcp` (a tool call with no calling turn), or `unknown`. The channel fields are set only for a chat-channel start,
/// and [sessionKey] alone for a web-chat one. Records persisted before origins existed read as [unknown].
class RunOrigin {
  /// Where the work was started.
  final String surface;

  /// Channel type name of the originating chat turn.
  final String? channelType;

  /// Recipient the originating chat turn replies to.
  final String? recipientId;

  /// Thread identity within the recipient, when the channel threads.
  final String? threadId;

  /// Session key of the originating turn.
  final String? sessionKey;

  /// Sender of the originating chat message.
  final String? senderId;

  /// Principal that started a workflow run (`operator`, `github`, `agent`); null for a task, whose starter is its
  /// `createdBy`, and for a run started before starters were recorded.
  final String? starter;

  /// Creates an origin for [surface]. Only [fromJson] checks that it is a listed surface name.
  const new({
    required this.surface,
    this.channelType,
    this.recipientId,
    this.threadId,
    this.sessionKey,
    this.senderId,
    this.starter,
  });

  /// The origin of work whose start was not recorded.
  static const unknown = RunOrigin(surface: 'unknown');

  /// The channel fields of a chat start, or null when this origin is not one.
  ///
  /// The one definition of a chat origin: channel type, recipient and session key all set. Every reader that
  /// delivers to, notifies, or acts as the requester checks this, so a web-chat session key never reaches a channel.
  ({String channelType, String recipientId, String sessionKey})? get chat =>
      switch ((channelType, recipientId, sessionKey)) {
        (final String channelType, final String recipientId, final String sessionKey) => (
          channelType: channelType,
          recipientId: recipientId,
          sessionKey: sessionKey,
        ),
        _ => null,
      };

  /// Serializes this origin to a JSON-ready map; [starter] is written only when set.
  Map<String, dynamic> toJson() => {
    'surface': surface,
    'channelType': channelType,
    'recipientId': recipientId,
    'threadId': threadId,
    'sessionKey': sessionKey,
    'senderId': senderId,
    'starter': ?starter,
  };

  /// Reconstructs an origin from [json].
  ///
  /// A null [json] reads as [unknown]. A non-null value that is not a map of the known shape, or names an unlisted
  /// surface, throws a [FormatException] rather than inventing provenance.
  factory fromJson(Object? json) {
    if (json == null) return unknown;
    if (json is! Map) throw FormatException('Run origin must be a JSON object, got ${json.runtimeType}');
    final surface = json['surface'];
    if (surface is! String || !(_nonChannelSurfaces.contains(surface) || _channelSurfaces.contains(surface))) {
      throw FormatException('Unknown run origin surface: $surface');
    }
    return RunOrigin(
      surface: surface,
      channelType: _optionalString(json, 'channelType'),
      recipientId: _optionalString(json, 'recipientId'),
      threadId: _optionalString(json, 'threadId'),
      sessionKey: _optionalString(json, 'sessionKey'),
      senderId: _optionalString(json, 'senderId'),
      starter: _optionalString(json, 'starter'),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is RunOrigin &&
      other.surface == surface &&
      other.channelType == channelType &&
      other.recipientId == recipientId &&
      other.threadId == threadId &&
      other.sessionKey == sessionKey &&
      other.senderId == senderId &&
      other.starter == starter;

  @override
  int get hashCode => Object.hash(surface, channelType, recipientId, threadId, sessionKey, senderId, starter);

  @override
  String toString() => 'RunOrigin(${toJson()})';
}

String? _optionalString(Map<dynamic, dynamic> json, String key) {
  final value = json[key];
  if (value == null) return null;
  if (value is! String) throw FormatException('Run origin "$key" must be a string, got ${value.runtimeType}');
  return value;
}
