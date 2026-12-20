import 'package:dartclaw_kernel/dartclaw_kernel.dart' show ChannelType;

import '../scoping/allowlist_row_ref.dart';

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

  /// The host-captured allowlist row for work delegated by a channel turn.
  final AllowlistRowRef? admittingRow;

  /// Host-captured identity of the initiating channel message.
  final String? requestId;

  /// Host proof of the effective execution binding of the admitting channel.
  final String? workBindingProof;

  /// Creates an origin for [surface]. Only [fromJson] checks that it is a listed surface name.
  const new({
    required this.surface,
    this.channelType,
    this.recipientId,
    this.threadId,
    this.sessionKey,
    this.senderId,
    this.starter,
    this.admittingRow,
    this.requestId,
    this.workBindingProof,
  });

  /// The origin of work whose start was not recorded.
  static const unknown = RunOrigin(surface: 'unknown');

  /// Whether this origin identifies a channel, including incomplete historical records.
  bool get isChannelOrigin =>
      channelType != null ||
      admittingRow != null ||
      (surface != ChannelType.web.name && _channelSurfaces.contains(surface));

  /// The channel reply destination when channel type, recipient and session key are all set.
  /// Delegated work can inherit [admittingRow] even when the reply destination is incomplete.
  ({String channelType, String recipientId, String sessionKey})? get chat =>
      switch ((channelType, recipientId, sessionKey)) {
        (final String channelType, final String recipientId, final String sessionKey) => (
          channelType: channelType,
          recipientId: recipientId,
          sessionKey: sessionKey,
        ),
        _ => null,
      };

  Map<String, dynamic> toJson() => {
    'surface': surface,
    'channelType': channelType,
    'recipientId': recipientId,
    'threadId': threadId,
    'sessionKey': sessionKey,
    'senderId': senderId,
    'starter': ?starter,
    'admittingRow': ?admittingRow?.id,
    'requestId': ?requestId,
    'workBindingProof': ?workBindingProof,
  };

  /// Reconstructs an origin from [json].
  ///
  /// A null [json] reads as [unknown]. A non-null value that is not a map of the known shape, or names an unlisted
  /// surface, throws a [FormatException] rather than inventing provenance.
  /// [allowLegacyTaskOrigin] accepts the old task shape with a channel type, recipient and session key but no surface.
  factory fromJson(Object? json, {bool allowLegacyTaskOrigin = false}) {
    if (json == null) return unknown;
    if (json is! Map) throw FormatException('Run origin must be a JSON object, got ${json.runtimeType}');
    final legacy = allowLegacyTaskOrigin && !json.containsKey('surface');
    final surface = json[legacy ? 'channelType' : 'surface'];
    if (surface is! String ||
        (!legacy && !_nonChannelSurfaces.contains(surface) && !_channelSurfaces.contains(surface))) {
      throw FormatException('Unknown run origin surface: $surface');
    }
    final recipientId = _optionalString(json, 'recipientId');
    final sessionKey = _optionalString(json, 'sessionKey');
    if (legacy && (recipientId == null || sessionKey == null)) {
      throw const FormatException('Legacy task origin requires a recipient and session key');
    }
    return RunOrigin(
      surface: surface,
      channelType: _optionalString(json, 'channelType'),
      recipientId: recipientId,
      threadId: _optionalString(json, 'threadId'),
      sessionKey: sessionKey,
      senderId: _optionalString(json, 'senderId'),
      starter: _optionalString(json, 'starter'),
      requestId: _optionalString(json, 'requestId'),
      workBindingProof: _optionalString(json, 'workBindingProof'),
      admittingRow: switch (json) {
        {'admittingRow': final String id} => _parseAdmittingRow(id),
        {'admittingRow': final value} => throw FormatException('Run origin "admittingRow" must be a string', value),
        _ => null,
      },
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
      other.starter == starter &&
      other.admittingRow == admittingRow &&
      other.requestId == requestId &&
      other.workBindingProof == workBindingProof;

  @override
  int get hashCode => Object.hash(
    surface,
    channelType,
    recipientId,
    threadId,
    sessionKey,
    senderId,
    starter,
    admittingRow,
    requestId,
    workBindingProof,
  );

  @override
  String toString() => 'RunOrigin(${toJson()})';
}

AllowlistRowRef _parseAdmittingRow(String id) {
  try {
    return AllowlistRowRef.parse(id);
  } on FormatException {
    throw FormatException('Invalid run origin "admittingRow"', id);
  }
}

String? _optionalString(Map<dynamic, dynamic> json, String key) {
  final value = json[key];
  if (value == null) return null;
  if (value is! String) throw FormatException('Run origin "$key" must be a string, got ${value.runtimeType}');
  return value;
}
