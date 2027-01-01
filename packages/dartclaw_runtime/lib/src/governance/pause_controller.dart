import 'dart:async';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:logging/logging.dart';

/// Result of attempting to enqueue a message during pause.
enum QueueResult {
  /// Message was successfully queued.
  queued,

  /// Queue is at capacity — message was not queued.
  full,
}

/// An inbound message held during a pause, ready to re-enter the channel queue.
class PausedChannelTurn {
  /// The route selected before the pause intercepted the message.
  final Zone? admission;
  final String sessionKey;

  /// The original message with its channel routing context intact.
  final ChannelMessage message;

  /// The transport that received the original messages.
  final Channel channel;

  /// Creates an entry for the pause queue.
  const new({required this.sessionKey, required this.message, required this.channel, this.admission});
}

/// In-memory pause state controller.
///
/// Tracks pause/resume state, queues inbound messages while paused, and
/// supplies them in admission order to the channel queue on resume.
///
/// The serving channel owner reconstructs eligible, acknowledged originals into a recovery pause.
class PauseController {
  static final _log = Logger('PauseController');

  /// Maximum number of messages that can be queued while paused.
  final int maxQueueSize;

  bool _paused = false;
  String? _pausedBy;
  DateTime? _pausedAt;
  final List<PausedChannelTurn> _queue = [];

  new({this.maxQueueSize = 200});

  /// Whether the agent is currently paused.
  bool get isPaused => _paused;

  /// Name of the admin who initiated the pause, or null if not paused.
  String? get pausedBy => _pausedBy;

  /// Time the pause was initiated, or null if not paused.
  DateTime? get pausedAt => _pausedAt;

  /// Number of messages currently in the queue.
  int get queueDepth => _queue.length;

  /// One entry per original that will join this conversation on resume.
  Iterable<String> sendersFor(String sessionKey) =>
      _queue.where((entry) => entry.sessionKey == sessionKey).map((entry) => entry.message.senderJid);

  /// Set paused state. Returns `true` if newly paused, `false` if already paused (idempotent).
  bool pause(String adminName) {
    if (_paused) return false;
    _paused = true;
    _pausedBy = adminName;
    _pausedAt = DateTime.now();
    _log.info('Agent paused by $adminName');
    return true;
  }

  /// Enqueue a message during pause. Returns [QueueResult.queued] or [QueueResult.full].
  QueueResult enqueue(
    ChannelMessage message,
    Channel channel,
    String sessionKey, {
    int maxPauseQueued = 0,
    bool Function(String senderId)? isAdmin,
  }) {
    if (_queue.length >= maxQueueSize) {
      return QueueResult.full;
    }
    if (maxPauseQueued > 0 && !(isAdmin?.call(message.senderJid) ?? false)) {
      final senderCount = _queue.where((entry) => entry.message.senderJid == message.senderJid).length;
      if (senderCount >= maxPauseQueued) {
        return QueueResult.full;
      }
    }
    _queue.add(PausedChannelTurn(sessionKey: sessionKey, message: message, channel: channel, admission: Zone.current));
    return QueueResult.queued;
  }

  /// Drain original messages in admission order.
  ///
  /// Replay keeps each DM row and native thread separate, even in a shared session.
  /// Clears the queue and unpauses atomically.
  /// Returns `null` if not currently paused.
  List<PausedChannelTurn>? drain() {
    if (!_paused) return null;
    final result = List.of(_queue);
    _queue.clear();
    _paused = false;
    _pausedBy = null;
    _pausedAt = null;
    _log.info('Agent resumed — drained ${result.length} message(s)');
    return result;
  }

  /// Reset all state (e.g. on server restart). Discards queued messages.
  void reset() {
    _queue.clear();
    _paused = false;
    _pausedBy = null;
    _pausedAt = null;
  }
}
