import 'dart:async';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';

import '../scoping/group_config_resolver.dart';
import '../scoping/group_entry.dart';
import '../scoping/live_scope_config.dart';
import '../storage/postgres_backend.dart';
import 'channel.dart';
import 'channel_task_bridge.dart';
import 'message_queue.dart';
import 'recipient_resolver.dart';
import 'threaded_notifications.dart';

/// Manages channel registration, lifecycle, and inbound message routing.
///
/// [ChannelTaskBridge] handles reserved commands and per-sender rate limits
/// before messages reach the session queue.
class ChannelManager {
  static final _log = Logger('ChannelManager');

  final PostgresInterlock? writer;
  final MessageQueue queue;
  final ChannelConfig config;
  final LiveScopeConfig liveScopeConfig;
  final GroupConfigResolver? _rows;
  final ChannelTaskBridge? _taskBridge;
  final List<Channel> _channels = [];
  final _revokedGroups = <(ChannelType, String)>{};

  // Pause state callbacks — injected from PauseController in dartclaw_runtime.
  // Using callbacks keeps dartclaw_core free of server dependencies.
  final bool Function()? _isPaused;
  final bool Function(ChannelMessage, Channel, String)? _enqueueForPause;
  final String Function()? _pausedByName;
  final Future<bool> Function(ChannelMessage, Channel, String)? persistHeld;

  new({
    this.writer,
    this.persistHeld,
    required this.queue,
    required this.config,
    LiveScopeConfig? liveScopeConfig,

    /// The allowlist rows a message's agent binding is looked up in; without
    /// one every conversation runs as the primary agent.
    GroupConfigResolver? groupConfigResolver,
    ChannelTaskBridge? taskBridge,

    /// Returns `true` if the agent is currently paused.
    bool Function()? isPaused,

    /// Enqueues a message during pause. Returns `true` if queued, `false` if queue full.
    bool Function(ChannelMessage, Channel, String)? enqueueForPause,

    /// Returns the name of the admin who initiated the pause (for acknowledgment).
    String Function()? pausedByName,
  }) : liveScopeConfig = liveScopeConfig ?? LiveScopeConfig(const SessionScopeConfig.defaults()),
       _rows = groupConfigResolver,
       _taskBridge = taskBridge,
       _isPaused = isPaused,
       _enqueueForPause = enqueueForPause,
       _pausedByName = pausedByName;

  List<Channel> get channels => List.unmodifiable(_channels);

  void registerChannel(Channel channel) {
    _channels.add(channel);
    _log.info('Registered channel: ${channel.name} (${channel.type})');
  }

  /// The threading declaration of the registered channel of [channelType], or
  /// `null` when none is registered or it declares none.
  ThreadedNotifications? threadedNotificationsFor(String channelType) {
    for (final channel in _channels) {
      if (channel.type.name == channelType) return channel.threadedNotifications;
    }
    return null;
  }

  /// Route an inbound message to the appropriate session via the queue.
  ///
  /// If a [ChannelTaskBridge] is wired, it is consulted first. When the bridge
  /// handles the message (returns `true`), routing stops. Otherwise, the message
  /// is enqueued for normal session processing.
  ///
  /// Drops the message with a warning if no registered channel owns the sender JID.
  void handleInboundMessage(ChannelMessage message) {
    final owner = writer;
    if (owner == null) return _handleInbound(message);
    if (owner.canDispatch) owner.admit(() => _handleInbound(message));
  }

  void _handleInbound(ChannelMessage message) {
    final channel = _findOwningChannel(message);
    if (channel == null) {
      _log.warning('No channel owns JID "${message.senderJid}" — dropping message ${message.id}');
      return;
    }

    if (isGroupRevoked(message.channelType, message.groupJid)) {
      _log.warning('Dropped message ${message.id} from a removed group');
      return;
    }
    final sessionKey = deriveSessionKey(message);
    final taskBridge = _taskBridge;
    if (taskBridge?.isReservedCommand(message.text) != true && _isPaused?.call() == true) {
      unawaited(
        _hold(message, channel, sessionKey).catchError((Object error) {
          _log.warning('Could not commit held message ${message.id} (${error.runtimeType})');
        }),
      );
      return;
    }

    if (taskBridge != null) {
      unawaited(
        taskBridge.tryHandle(message, channel).then((handled) {
          if (!handled && writer?.canDispatch != false) queue.enqueue(message, channel, sessionKey);
        }),
      );
      return;
    }

    queue.enqueue(message, channel, sessionKey);
  }

  /// A persisted removal prevents further use of that group before restart.
  void revokeGroup(ChannelType channel, String groupId) => _revokedGroups.add((channel, groupId));

  bool isGroupRevoked(ChannelType channel, String? groupId) => _revokedGroups.contains((channel, groupId));

  /// Forgets the loaded development grant when settings remove a DM's allowlist row.
  void revokeDmDevelopment(ChannelType channel, String peerId) => _rows?.revokeDmDevelopment(channel, peerId);

  /// Applies the development grant an administrator stored while approving a DM pairing.
  void grantDmDevelopment(ChannelType channel, String peerId) => _rows?.grantDmDevelopment(channel, peerId);

  /// Checks that a direct result can still use the conversation that admitted it.
  bool canDeliver(String sessionKey, ChannelMessage message, Channel channel, {bool dmAllowed = true}) {
    if (writer?.canDispatch == false) return false;
    final group = message.groupJid;
    final recipient = resolveRecipientId(message);
    final refusal = switch (message) {
      _ when isGroupRevoked(message.channelType, message.groupJid) || (group == null && !dmAllowed) =>
        'channel access was removed',
      _ when group != null && recipient != group => 'destination differs from the admitted group',
      _
          when message.threadId != null &&
              channel.threadedNotifications != null &&
              channel.threadedNotifications!.extractThread(message.metadata) == null =>
        'thread no longer matches the destination',
      _ when deriveSessionKey(message) != sessionKey => 'conversation route changed since admission',
      _ => null,
    };
    if (refusal == null) return true;
    _log.warning('Direct channel delivery refused for message ${message.id}: $refusal');
    return false;
  }

  /// The loaded group row for a group message, or the sender's loaded DM
  /// row. Null if no row matches or no resolver is wired.
  GroupEntry? resolveRow(ChannelMessage message) =>
      _rows?.resolveRow(message.channelType, groupId: message.groupJid, peerId: message.senderJid);

  /// Returns the loaded DM row for a delivery target, if one matches.
  GroupEntry? resolveDmRow(ChannelType channelType, String peerId) => _rows?.resolveDm(channelType, peerId);

  /// Derive a deterministic session key from a channel message.
  ///
  /// Uses the current live scope config to select the appropriate [SessionKey]
  /// factory; per-channel overrides are resolved via [SessionScopeConfig.forChannel].
  /// The key's agent component is the row's `agent`, else `main`, so a bound
  /// row opens that agent's session under the same scope rule.
  ///
  /// A message carrying [threadIdMetadataKey] adds that thread to the key under
  /// every scope, so each thread is its own session.
  String deriveSessionKey(ChannelMessage message) {
    final channelType = message.channelType.name;
    final resolved = liveScopeConfig.current.forChannel(channelType);
    final agentId = resolveRow(message)?.agent ?? 'main';
    final threadId = message.threadId;

    if (message.groupJid != null) {
      final groupScope = resolved.groupScope ?? liveScopeConfig.current.groupScope;
      return switch (groupScope) {
        GroupScope.shared => SessionKey.groupShared(
          agentId: agentId,
          channelType: channelType,
          groupId: message.groupJid!,
          threadId: threadId,
        ),
        GroupScope.perMember => SessionKey.groupPerMember(
          agentId: agentId,
          channelType: channelType,
          groupId: message.groupJid!,
          peerId: message.senderJid,
          threadId: threadId,
        ),
      };
    }

    final dmScope = resolved.dmScope ?? liveScopeConfig.current.dmScope;
    return switch (dmScope) {
      DmScope.shared => SessionKey.dmShared(agentId: agentId, threadId: threadId),
      DmScope.perContact => SessionKey.dmPerContact(agentId: agentId, peerId: message.senderJid, threadId: threadId),
      DmScope.perChannelContact => SessionKey.dmPerChannelContact(
        agentId: agentId,
        channelType: channelType,
        peerId: message.senderJid,
        threadId: threadId,
      ),
    };
  }

  /// Connect all registered channels.
  Future<void> connectAll() async {
    for (final channel in _channels) {
      try {
        await channel.connect();
        _log.info('Started channel: ${channel.name}');
      } catch (e, st) {
        _log.severe('Failed to connect channel ${channel.name}', e, st);
      }
    }
  }

  /// Disconnect all registered channels.
  Future<void> disconnectAll() async {
    for (final channel in _channels) {
      try {
        await channel.disconnect();
        _log.info('Disconnected channel: ${channel.name}');
      } catch (e, st) {
        _log.warning('Failed to disconnect channel ${channel.name}', e, st);
      }
    }
  }

  /// Restores a held original only through its registered native transport.
  bool restoreHeld(ChannelMessage message, String grant, String? Function(ChannelMessage, Channel) currentGrant) {
    final channel = _findOwningChannel(message);
    if (channel == null || currentGrant(message, channel) != grant) return false;
    return _enqueueForPause?.call(message, channel, deriveSessionKey(message)) ?? false;
  }

  /// Disconnect all channels and dispose the queue.
  Future<void> dispose() async {
    await disconnectAll();
    queue.dispose();
  }

  Future<void> _hold(ChannelMessage message, Channel channel, String sessionKey) async {
    final adminName = _pausedByName?.call() ?? 'admin';
    var queued = queue.canEnqueue(sessionKey, message.senderJid);
    final persist = persistHeld;
    if (queued && persist != null) {
      if (!await persist(message, channel, sessionKey) || writer?.canDispatch == false) return;
      if (_isPaused?.call() != true) {
        queue.enqueue(message, channel, sessionKey);
        return;
      }
    }
    queued = queued && (_enqueueForPause?.call(message, channel, sessionKey) ?? false);
    if (!queued && persist != null) await queue.claims?.decline(message);
    _sendPauseAcknowledgment(message, channel, queued: queued, adminName: adminName);
  }

  void _sendPauseAcknowledgment(
    ChannelMessage message,
    Channel channel, {
    required bool queued,
    required String adminName,
  }) {
    final recipientId = resolveRecipientId(message);
    final text = queued
        ? 'Agent is paused by $adminName. Your message has been queued and will be delivered on resume.'
        : 'Agent is paused. Queue is full — message could not be queued.';
    final threadId = message.threadId;
    final response = ChannelResponse(
      text: text,
      metadata: {sourceMessageIdMetadataKey: message.id, threadIdMetadataKey: ?threadId},
    );
    channel.sendMessage(recipientId, response).catchError((Object e) {
      _log.warning('Failed to send pause acknowledgment to ${message.senderJid}', e);
    });
  }

  Channel? _findOwningChannel(ChannelMessage message) {
    final candidates = <String>[
      message.senderJid,
      if (message.groupJid != null) message.groupJid!,
      if (message.metadata['spaceName'] case final String spaceName) spaceName,
    ];

    for (final channel in _channels) {
      if (channel.type != message.channelType) continue;
      for (final jid in candidates) {
        if (channel.ownsJid(jid)) return channel;
      }
    }
    return null;
  }
}
