import 'dart:async';
import 'dart:collection';
import 'dart:math';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';

import 'channel.dart';
import 'recipient_resolver.dart';

// ---------------------------------------------------------------------------
// BudgetExhaustedError
// ---------------------------------------------------------------------------

/// Marker interface for budget exhaustion errors.
///
/// [MessageQueue] checks for this type to skip retry and send a polite
/// rejection. Implemented by `BudgetExhaustedException` in `dartclaw_runtime`.
/// Using an abstract interface avoids a circular package dependency.
abstract interface class BudgetExhaustedError {
  int get tokensUsed;
  int get budget;
}

/// Callback for dispatching a coalesced message to the turn manager.
/// Returns the response text to send back via the channel.
typedef TurnDispatcher = Future<String> Function(
  String sessionKey,
  String message, {
  required ChannelType channelType,
  String? senderJid,
  String? senderDisplayName,
  String? groupJid,
  String? recipientId,
  String? threadId,
  List<ChannelAttachment> attachments,
  List<ChannelMessage> originals,
});

/// Revalidates the channel route before delivering any result.
typedef ChannelDeliveryCheck = bool Function(String sessionKey, ChannelMessage message, Channel channel);

/// Observer for a queued turn. Can watch the running response future and
/// optionally suppress the normal send when the response was already delivered.
typedef TurnObserver = Future<bool> Function(
  String sessionKey,
  ChannelMessage message,
  Channel sourceChannel,
  String recipientJid,
  Future<String> responseFuture,
);

enum _QueueLimit { session, sender }

typedef _DebounceKey = ({String sessionKey, Channel channel, String senderJid, String recipient, String? threadId});

class _QueueEntry(final _DebounceKey route, final List<ChannelMessage> originals) {
  ChannelMessage get message => originals.last;
  Channel get sourceChannel => route.channel;
  String get sessionKey => route.sessionKey;
  String get senderJid => route.senderJid;
}

/// Channel-agnostic message queue with debounce, per-session FIFO, global
/// concurrency cap, and reply-delivery retry with dead-letter. A turn is
/// dispatched once; only sending its reply is retried.
class MessageQueue {
  static final _log = Logger('MessageQueue');
  static const _typingOperationTimeout = Duration(seconds: 3);

  final Duration debounceWindow;
  final int maxQueueDepth;
  final int maxQueued;
  final RetryPolicy defaultRetryPolicy;
  final QueueStrategy queueStrategy;
  final TurnDispatcher _dispatcher;
  final TurnObserver? _turnObserver;
  final ChannelDeliveryCheck? _canDeliver;
  final MessageRedactor? _redactor;
  final Random _random;
  final bool Function(String senderId)? _isAdmin;

  final Iterable<String> Function(String sessionKey)? _pausedSenders;

  _DebounceBuffer? _debounce;

  /// Per-session FIFO queues.
  final Map<String, Queue<_QueueEntry>> _sessionQueues = {};

  /// Tracks the round-robin sender rotation per session when [queueStrategy] is fair.
  final Map<String, Queue<String>> _fairSenderRotation = {};

  /// Sender currently being processed per session when [queueStrategy] is fair.
  final Map<String, String> _activeFairSender = {};

  /// Sender most recently served per session when [queueStrategy] is fair.
  final Map<String, String> _lastFairSender = {};

  /// Per-session processing flag — true while a turn is executing for that session.
  final Map<String, bool> _processing = {};

  int _maxConcurrentTurns;

  /// Slots in use: running turns plus slots already handed to a waiter that
  /// has not resumed yet.
  int _activeCount = 0;

  /// Entries waiting for a concurrency slot.
  final Queue<Completer<void>> _waitQueue = Queue();

  bool _disposed = false;

  new({
    this.debounceWindow = const Duration(milliseconds: 1000),
    int maxConcurrentTurns = 3,
    this.maxQueueDepth = 100,
    this.maxQueued = 0,
    this.defaultRetryPolicy = const RetryPolicy(),
    this.queueStrategy = QueueStrategy.fifo,
    required TurnDispatcher dispatcher,
    TurnObserver? turnObserver,
    ChannelDeliveryCheck? canDeliver,
    MessageRedactor? redactor,
    Random? random,
    bool Function(String senderId)? isAdmin,
    Iterable<String> Function(String sessionKey)? pausedSenders,
  }) : _pausedSenders = pausedSenders,
       _maxConcurrentTurns = maxConcurrentTurns,
       _dispatcher = dispatcher,
       _turnObserver = turnObserver,
       _canDeliver = canDeliver,
       _redactor = redactor,
       _random = random ?? Random.secure(),
       _isAdmin = isAdmin;

  int get maxConcurrentTurns => _maxConcurrentTurns;

  /// Raising the cap admits waiting entries up to the new cap at once. Lowering
  /// it admits nothing new until in-flight turns drop below it; running turns
  /// are never cancelled.
  set maxConcurrentTurns(int value) {
    _maxConcurrentTurns = value;
    _admitWaiters();
  }

  /// Includes paused originals so a positive acknowledgement reserves room
  /// for replay, even when an earlier task-bridge lookup finishes late.
  bool canEnqueue(String sessionKey, String sender) => !_disposed && _limit(sessionKey, sender) == null;

  _QueueLimit? _limit(String sessionKey, String sender) {
    var total = 0;
    var fromSender = 0;
    void count(String jid, int number) {
      total += number;
      if (jid == sender) fromSender += number;
    }

    for (final entry in _sessionQueues[sessionKey] ?? const <_QueueEntry>[]) {
      count(entry.senderJid, entry.originals.length);
    }
    final pending = _debounce;
    if (pending != null && pending.route.sessionKey == sessionKey) {
      count(pending.route.senderJid, pending.originals.length);
    }
    for (final jid in _pausedSenders?.call(sessionKey) ?? const <String>[]) {
      count(jid, 1);
    }
    if (total >= maxQueueDepth) return _QueueLimit.session;
    if (maxQueued > 0 && fromSender >= maxQueued && !(_isAdmin?.call(sender) ?? false)) return _QueueLimit.sender;
    return null;
  }

  /// Enqueue an inbound channel message for processing.
  ///
  /// Consecutive messages from the same sender on the same route can share a turn.
  /// Returns immediately. Sends a busy response if queue is full.
  void enqueue(ChannelMessage message, Channel sourceChannel, String sessionKey) {
    if (_disposed) return;

    final route = (
      sessionKey: sessionKey,
      channel: sourceChannel,
      senderJid: message.senderJid,
      recipient: resolveRecipientId(message),
      threadId: message.threadId,
    );

    final existing = _debounce;
    if (existing != null && existing.route != route) flushDebounce();
    switch (_limit(sessionKey, route.senderJid)) {
      case _QueueLimit.session:
        _log.warning('Queue full for $sessionKey — sending busy response');
        unawaited(_sendBusy(sourceChannel, message));
        return;
      case _QueueLimit.sender:
        _log.info('Per-sender queue limit reached for ${route.senderJid} in $sessionKey');
        unawaited(_sendQueueFull(sourceChannel, message));
        return;
      case null:
        break;
    }

    final buffer = _debounce ?? _DebounceBuffer(route);
    buffer.originals.add(message);
    _debounce = buffer;
    if (debounceWindow == Duration.zero) {
      flushDebounce();
    } else {
      buffer.timer?.cancel();
      buffer.timer = Timer(debounceWindow, flushDebounce);
    }
  }

  /// Queues the last contiguous batch immediately after a pause drain.
  void flushDebounce() {
    final pending = _debounce;
    if (pending == null) return;
    _debounce = null;
    pending.timer?.cancel();
    final entry = _QueueEntry(pending.route, pending.originals);
    _sessionQueues.putIfAbsent(entry.sessionKey, Queue.new).add(entry);
    _trackFairSender(entry.sessionKey, entry.senderJid);
    _processSession(entry.sessionKey);
  }

  /// Cancel all pending timers and drain queues.
  void dispose() {
    _disposed = true;
    _debounce?.timer?.cancel();
    _debounce = null;
    _sessionQueues.clear();
    _fairSenderRotation.clear();
    _activeFairSender.clear();
    _lastFairSender.clear();
    _processing.clear();
    // Normal completion: each waiter's loop sees `_disposed` and stops, where an
    // error would escape its unawaited future.
    for (final c in _waitQueue) {
      c.complete();
    }
    _waitQueue.clear();
  }

  // ---- Internals ----

  /// Process the next entry in a session's FIFO, respecting global concurrency.
  void _processSession(String sessionKey) {
    if (_disposed) return;
    if (_processing[sessionKey] == true) return; // already processing
    final queue = _sessionQueues[sessionKey];
    if (queue == null || queue.isEmpty) return;

    _processing[sessionKey] = true;
    unawaited(_processNext(sessionKey));
  }

  Future<void> _processNext(String sessionKey) async {
    try {
      while (!_disposed) {
        final queue = _sessionQueues[sessionKey];
        if (queue == null || queue.isEmpty) break;

        // Wait for concurrency slot
        await _acquireSlot();
        if (_disposed) break;

        final entry = _removeNextEntry(sessionKey, queue);
        if (queueStrategy == QueueStrategy.fair) {
          _activeFairSender[sessionKey] = entry.senderJid;
        }
        try {
          final recipientJid = entry.route.recipient;
          if (_deliveryAllowed(entry)) await _setTyping(entry, isTyping: true);
          late final String response;
          var skipSend = false;
          try {
            final responseFuture = _dispatcher(
              entry.sessionKey,
              entry.originals.map((message) => message.text).join('\n'),
              channelType: entry.sourceChannel.type,
              senderJid: entry.message.senderJid,
              senderDisplayName: entry.message.senderDisplayName,
              groupJid: entry.message.groupJid,
              recipientId: recipientJid,
              threadId: entry.sourceChannel.threadedNotifications?.extractThread(entry.message.metadata),
              attachments: [for (final message in entry.originals) ...message.attachments],
              originals: entry.originals,
            );
            final redactedResponseFuture = responseFuture.then((response) => _redactor?.redact(response) ?? response);
            final observer = _turnObserver;
            final skipSendFuture = observer != null
                ? observer(entry.sessionKey, entry.message, entry.sourceChannel, recipientJid, redactedResponseFuture)
                : null;
            response = await redactedResponseFuture;
            skipSend = skipSendFuture != null
                ? await skipSendFuture.catchError((Object e, StackTrace st) {
                    _log.warning('Turn observer failed for ${entry.sessionKey}', e, st);
                    return false;
                  })
                : false;
          } finally {
            await _setTyping(entry, isTyping: false);
          }
          if (skipSend) {
            continue;
          }
          final formatted = entry.sourceChannel
              .formatResponse(response)
              .map(
                (chunk) => ChannelResponse(
                  text: chunk.text,
                  mediaAttachments: chunk.mediaAttachments,
                  metadata: {
                    ...chunk.metadata,
                    ..._threadMetadata(entry.message),
                    if (entry.message.metadata['messageName'] case final String messageName) 'messageName': messageName,
                    if (entry.message.metadata['messageCreateTime'] case final String createTime)
                      'messageCreateTime': createTime,
                    if (entry.message.metadata['senderDisplayName'] case final String senderDisplayName)
                      'senderDisplayName': senderDisplayName,
                    if (entry.message.metadata['spaceType'] case final String spaceType) 'spaceType': spaceType,
                  },
                  replyToMessageId: entry.message.metadata['messageName'] as String?,
                  canDeliver: () => _deliveryAllowed(entry),
                ),
              );
          for (final chunk in formatted) {
            if (!await _deliverChunk(entry, chunk)) break;
          }
        } on BudgetExhaustedError catch (e) {
          // Budget exhausted — no retry; send a polite rejection.
          _log.warning(
            'Turn blocked for ${entry.sessionKey}: daily token budget exhausted '
            '(${e.tokensUsed}/${e.budget} tokens)',
          );
          try {
            if (!_deliveryAllowed(entry)) continue;
            final recipientJid = entry.route.recipient;
            await entry.sourceChannel.sendMessage(
              recipientJid,
              ChannelResponse(
                text:
                    'Daily token budget exhausted (${e.tokensUsed}/${e.budget} tokens, 100%). '
                    'New turns are blocked until the daily budget resets. '
                    'An admin can increase the budget via the web dashboard.',
                metadata: _threadMetadata(entry.message),
                canDeliver: () => _deliveryAllowed(entry),
              ),
            );
          } catch (sendErr) {
            _log.warning('Failed to send budget-exhaustion notification', sendErr);
          }
        } catch (e, st) {
          // The turn ran (or failed to start) exactly once; re-running it would
          // persist the user message again and repeat the agent turn's cost.
          _log.severe('Turn failed for ${entry.sessionKey} (message ${entry.message.id}); not retrying', e, st);
          try {
            if (!_deliveryAllowed(entry)) continue;
            final recipientJid = entry.route.recipient;
            await entry.sourceChannel.sendMessage(
              recipientJid,
              ChannelResponse(
                text: 'Sorry, I was unable to process your message. Please try again later.',
                metadata: _threadMetadata(entry.message),
                canDeliver: () => _deliveryAllowed(entry),
              ),
            );
          } catch (sendErr) {
            _log.severe('Failed to send dispatch-failure notification', sendErr);
          }
        } finally {
          _onTurnComplete(sessionKey, entry.senderJid, queue);
          _releaseSlot();
        }
      }
    } finally {
      _processing.remove(sessionKey);
      // Clean up empty queue
      final q = _sessionQueues[sessionKey];
      if (q != null && q.isEmpty) {
        _sessionQueues.remove(sessionKey);
        _fairSenderRotation.remove(sessionKey);
        _lastFairSender.remove(sessionKey);
      }
      _activeFairSender.remove(sessionKey);
    }
  }

  _QueueEntry _removeNextEntry(String sessionKey, Queue<_QueueEntry> queue) {
    if (queueStrategy == QueueStrategy.fifo || queue.length <= 1) {
      return queue.removeFirst();
    }

    final rotation = _fairSenderRotation.putIfAbsent(sessionKey, Queue.new);
    if (rotation.isEmpty) {
      for (final entry in queue) {
        if (!rotation.contains(entry.senderJid)) {
          rotation.addLast(entry.senderJid);
        }
      }
    }
    final lastSender = _lastFairSender[sessionKey];
    if (lastSender != null && rotation.length > 1) {
      while (rotation.isNotEmpty && rotation.first == lastSender && rotation.length > 1) {
        rotation.addLast(rotation.removeFirst());
      }
    }

    while (rotation.isNotEmpty) {
      final senderJid = rotation.removeFirst();
      final entries = queue.toList();
      final entryIndex = entries.indexWhere((entry) => entry.senderJid == senderJid);
      if (entryIndex == -1) {
        continue;
      }

      final entry = entryIndex == 0 ? queue.removeFirst() : entries.removeAt(entryIndex);
      if (entryIndex > 0) {
        queue
          ..clear()
          ..addAll(entries);
      }
      if (queue.any((queued) => queued.senderJid == senderJid)) {
        rotation.addLast(senderJid);
      }
      return entry;
    }

    final fallback = queue.removeFirst();
    if (queue.any((queued) => queued.senderJid == fallback.senderJid)) {
      rotation.addLast(fallback.senderJid);
    }
    return fallback;
  }

  void _trackFairSender(String sessionKey, String senderJid) {
    if (queueStrategy != QueueStrategy.fair) return;
    if (_activeFairSender[sessionKey] == senderJid) return;
    final rotation = _fairSenderRotation.putIfAbsent(sessionKey, Queue.new);
    if (!rotation.contains(senderJid)) {
      rotation.addLast(senderJid);
    }
  }

  void _onTurnComplete(String sessionKey, String senderJid, Queue<_QueueEntry> queue) {
    if (queueStrategy != QueueStrategy.fair) return;
    _activeFairSender.remove(sessionKey);
    _lastFairSender[sessionKey] = senderJid;
    if (!queue.any((queued) => queued.senderJid == senderJid)) return;

    final rotation = _fairSenderRotation.putIfAbsent(sessionKey, Queue.new);
    if (!rotation.contains(senderJid)) {
      rotation.addLast(senderJid);
    }
  }

  Future<void> _acquireSlot() async {
    if (_activeCount < _maxConcurrentTurns) {
      _activeCount++;
      return;
    }
    final completer = Completer<void>();
    _waitQueue.add(completer);
    await completer.future;
  }

  void _releaseSlot() {
    _activeCount--;
    _admitWaiters();
  }

  /// Counts the slot for each admitted waiter at completion, so no caller that
  /// runs before the waiter resumes can see it as free.
  void _admitWaiters() {
    while (_activeCount < _maxConcurrentTurns && _waitQueue.isNotEmpty) {
      _activeCount++;
      _waitQueue.removeFirst().complete();
    }
  }

  /// Sends one reply chunk, retrying under [defaultRetryPolicy]. Returns false
  /// when the chunk is dead-lettered or the queue is disposed mid-backoff, so
  /// the caller stops sending the rest of the reply.
  Future<bool> _deliverChunk(_QueueEntry entry, ChannelResponse chunk) async {
    for (var attempt = 1; ; attempt++) {
      if (!chunk.mayDeliver) return false;
      try {
        await entry.sourceChannel.sendMessage(entry.route.recipient, chunk);
        return true;
      } catch (e, st) {
        if (attempt >= defaultRetryPolicy.maxAttempts) {
          _log.severe(
            'Dead-letter: reply to message ${entry.message.id} for ${entry.sessionKey} '
            'undeliverable after $attempt attempts',
            e,
            st,
          );
          return false;
        }
        final delay = _retryDelay(attempt);
        _log.warning(
          'Reply delivery failed for ${entry.sessionKey} (attempt $attempt/${defaultRetryPolicy.maxAttempts}), '
          'retrying in ${delay.inMilliseconds}ms',
          e,
        );
        await Future<void>.delayed(delay);
        if (_disposed) return false;
      }
    }
  }

  bool _deliveryAllowed(_QueueEntry entry) =>
      _canDeliver?.call(entry.sessionKey, entry.message, entry.sourceChannel) ?? true;

  Duration _retryDelay(int attempt) {
    final base = defaultRetryPolicy.baseDelay.inMilliseconds;
    final jitter = _random.nextDouble() * defaultRetryPolicy.jitterFactor;
    final delayMs = base * attempt * (1 + jitter);
    return Duration(milliseconds: delayMs.round());
  }

  Future<void> _sendBusy(Channel channel, ChannelMessage message) async {
    try {
      await channel.sendMessage(
        resolveRecipientId(message),
        ChannelResponse(text: 'I\'m currently busy. Please try again shortly.', metadata: _threadMetadata(message)),
      );
    } catch (e) {
      _log.warning('Failed to send busy response', e);
    }
  }

  Future<void> _setTyping(_QueueEntry entry, {required bool isTyping}) async {
    final channel = entry.sourceChannel;
    final recipientJid = entry.route.recipient;
    try {
      final operation = isTyping
          ? channel.startReplyTyping(recipientJid, entry.message)
          : channel.stopTyping(recipientJid);
      await operation.timeout(_typingOperationTimeout);
    } catch (error, stackTrace) {
      _log.warning('Failed to ${isTyping ? 'start' : 'stop'} typing for ${entry.sessionKey}', error, stackTrace);
    }
  }

  Future<void> _sendQueueFull(Channel channel, ChannelMessage message) async {
    try {
      await channel.sendMessage(
        resolveRecipientId(message),
        ChannelResponse(text: 'Queue full -- try again shortly.', metadata: _threadMetadata(message)),
      );
    } catch (e) {
      _log.warning('Failed to send queue-full response', e);
    }
  }

  /// What lets a channel post a reply into the thread [message] arrived in.
  static Map<String, dynamic> _threadMetadata(ChannelMessage message) {
    final threadId = message.threadId;
    return {sourceMessageIdMetadataKey: message.id, threadIdMetadataKey: ?threadId};
  }
}

class _DebounceBuffer(final _DebounceKey route) {
  final originals = <ChannelMessage>[];
  Timer? timer;
}
