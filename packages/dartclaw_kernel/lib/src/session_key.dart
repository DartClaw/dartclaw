/// Deterministic session key format: `agent:<agentId>:<scope>:<identifiers>`.
///
/// Factory methods pre-encode individual identifier components.
/// The [identifiers] field is stored as-is (already encoded by factories).
class SessionKey {
  /// Agent identifier embedded into the key prefix.
  final String agentId;

  /// Session scope such as `web`, `dm`, `group`, `cron`, or `task`.
  final String scope;

  /// Already-encoded trailing identifier payload for this scope.
  final String identifiers;

  /// Creates a parsed session key representation.
  const new({required this.agentId, required this.scope, this.identifiers = ''});

  /// Generates key string: `agent:<agentId>:<scope>:<identifiers>`.
  /// Identifiers are assumed to be pre-encoded by factory methods.
  @override
  String toString() => 'agent:$agentId:$scope:$identifiers';

  /// Parses a serialized key string back into a [SessionKey].
  factory parse(String key) {
    final parts = key.split(':');
    if (parts.length < 4 || parts[0] != 'agent') {
      throw FormatException('Invalid session key format: $key');
    }
    return SessionKey(agentId: parts[1], scope: parts[2], identifiers: parts.sublist(3).join(':'));
  }

  /// The conversation a `dm` or `group` key names, decoded, or `null` for any other scope and for a DM key
  /// that names no peer (the shared DM key).
  ///
  /// `channelType` is `null` for a per-contact DM key, which spans channels. `recipientId` is the peer of a DM
  /// key and the group of a group key. `threadId` is the key's `:thread:` suffix, when it has one.
  ({String? channelType, String recipientId, String? threadId})? get channelRoute {
    final (:base, :threadId) = _channelParts;
    switch (scope) {
      case 'dm' when base.length == 2:
        return (
          channelType: base[0] == 'contact' ? null : Uri.decodeComponent(base[0]),
          recipientId: Uri.decodeComponent(base[1]),
          threadId: threadId,
        );
      case 'group' when base.length == 2 || base.length == 3:
        return (
          channelType: Uri.decodeComponent(base[0]),
          recipientId: Uri.decodeComponent(base[1]),
          threadId: threadId,
        );
      default:
        return null;
    }
  }

  /// Sender component of a group-per-member key.
  String? get groupMemberId {
    final parts = _channelParts.base;
    return scope == 'group' && parts.length == 3 ? Uri.decodeComponent(parts.last) : null;
  }

  /// The native thread suffix, including on a shared DM key with no peer.
  String? get channelThreadId => scope == 'dm' || scope == 'group' ? _channelParts.threadId : null;

  ({List<String> base, String? threadId}) get _channelParts {
    final parts = identifiers.split(':');
    if ((parts.length >= 4 || (scope == 'dm' && parts.length == 3 && parts.first == 'shared')) &&
        parts[parts.length - 2] == 'thread') {
      return (base: parts.sublist(0, parts.length - 2), threadId: Uri.decodeComponent(parts.last));
    }
    return (base: parts, threadId: null);
  }

  /// Builds the shared primary web session key for [agentId].
  static String webSession({String agentId = 'main'}) => SessionKey(agentId: agentId, scope: 'web').toString();

  /// Builds a shared DM session key used by all DM contacts for [agentId].
  ///
  /// A non-null [threadId] gives each channel thread its own session.
  static String dmShared({String agentId = 'main', String? threadId}) =>
      SessionKey(agentId: agentId, scope: 'dm', identifiers: 'shared${_threadSuffix(threadId)}').toString();

  /// Builds a per-contact DM session key, shared by channels that report the same [peerId].
  ///
  /// A non-null [threadId] gives each channel thread its own session.
  static String dmPerContact({String agentId = 'main', required String peerId, String? threadId}) {
    if (peerId.isEmpty) throw ArgumentError('peerId must not be empty');
    return SessionKey(
      agentId: agentId,
      scope: 'dm',
      identifiers: 'contact:${Uri.encodeComponent(peerId)}${_threadSuffix(threadId)}',
    ).toString();
  }

  /// Builds a per-channel per-contact DM session key.
  ///
  /// A non-null [threadId] gives each channel thread its own session.
  static String dmPerChannelContact({
    String agentId = 'main',
    required String channelType,
    required String peerId,
    String? threadId,
  }) {
    if (peerId.isEmpty) throw ArgumentError('peerId must not be empty');
    return SessionKey(
      agentId: agentId,
      scope: 'dm',
      identifiers: '${Uri.encodeComponent(channelType)}:${Uri.encodeComponent(peerId)}${_threadSuffix(threadId)}',
    ).toString();
  }

  /// Builds a shared group session key for a channel group.
  ///
  /// A non-null [threadId] gives each channel thread its own session.
  static String groupShared({
    String agentId = 'main',
    required String channelType,
    required String groupId,
    String? threadId,
  }) {
    if (groupId.isEmpty) throw ArgumentError('groupId must not be empty');
    return SessionKey(
      agentId: agentId,
      scope: 'group',
      identifiers: '${Uri.encodeComponent(channelType)}:${Uri.encodeComponent(groupId)}${_threadSuffix(threadId)}',
    ).toString();
  }

  /// Builds a per-member group session key inside a specific group.
  ///
  /// A non-null [threadId] gives each channel thread its own session.
  static String groupPerMember({
    String agentId = 'main',
    required String channelType,
    required String groupId,
    required String peerId,
    String? threadId,
  }) {
    if (groupId.isEmpty) throw ArgumentError('groupId must not be empty');
    if (peerId.isEmpty) throw ArgumentError('peerId must not be empty');
    return SessionKey(
      agentId: agentId,
      scope: 'group',
      identifiers:
          '${Uri.encodeComponent(channelType)}:${Uri.encodeComponent(groupId)}:${Uri.encodeComponent(peerId)}'
          '${_threadSuffix(threadId)}',
    ).toString();
  }

  static String _threadSuffix(String? threadId) {
    if (threadId == null) return '';
    if (threadId.isEmpty) throw ArgumentError('threadId must not be empty');
    return ':thread:${Uri.encodeComponent(threadId)}';
  }

  /// Builds a scheduled-job session key for [jobId].
  static String cronSession({String agentId = 'main', required String jobId}) =>
      SessionKey(agentId: agentId, scope: 'cron', identifiers: Uri.encodeComponent(jobId)).toString();

  /// Builds a task-linked session key for [taskId].
  static String taskSession({String agentId = 'main', required String taskId}) {
    if (taskId.isEmpty) throw ArgumentError('taskId must not be empty');
    return SessionKey(agentId: agentId, scope: 'task', identifiers: Uri.encodeComponent(taskId)).toString();
  }

  /// Builds a logical-agent conversation key with an opaque [conversationId].
  static String logicalAgentSession({required String agentId, required String conversationId}) {
    if (agentId.isEmpty) throw ArgumentError('agentId must not be empty');
    if (conversationId.isEmpty) throw ArgumentError('conversationId must not be empty');
    return SessionKey(
      agentId: Uri.encodeComponent(agentId),
      scope: 'logical',
      identifiers: Uri.encodeComponent(conversationId),
    ).toString();
  }
}
