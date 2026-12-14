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
});

/// Observer for a queued turn. Can watch the running response future and
/// optionally suppress the normal send when the response was already delivered.
typedef TurnObserver = Future<bool> Function(
  String sessionKey,
  ChannelMessage message,
  Channel sourceChannel,
  String recipientJid,
  Future<String> responseFuture,
);

typedef _DebounceKey = ({String sessionKey, String senderJid, ChannelType channelType, String? threadId});

class _QueueEntry {
  final ChannelMessage message;
  final Channel sourceChannel;
  final String sessionKey;
  final String senderJid;

  new({required this.message, required this.sourceChannel, required this.sessionKey, required this.senderJid});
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
  final MessageRedactor? _redactor;
  final Random _random;
  final bool Function(String senderId)? _isAdmin;

  /// Per-sender debounce state: accumulated text + source info.
  final Map<_DebounceKey, _DebounceBuffer> _debounce = {};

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
    MessageRedactor? redactor,
    Random? random,
    bool Function(String senderId)? isAdmin,
  }) : _maxConcurrentTurns = maxConcurrentTurns,
       _dispatcher = dispatcher,
       _turnObserver = turnObserver,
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

  /// Enqueue an inbound channel message for processing.
  ///
  /// Messages from the same sender in the same session and thread are coalesced within the debounce window.
  /// Returns immediately. Sends a busy response if queue is full.
  void enqueue(ChannelMessage message, Channel sourceChannel, String sessionKey) {
    if (_disposed) return;

    // Check queue depth
    final queue = _sessionQueues[sessionKey];
    if (queue != null && queue.length >= maxQueueDepth) {
      _log.warning('Queue full for $sessionKey (${queue.length}/$maxQueueDepth) — sending busy response');
      _sendBusy(sourceChannel, message);
      return;
    }

    // Debounce: accumulate text within the window
    final debounceKey = (
      sessionKey: sessionKey,
      senderJid: message.senderJid,
      channelType: sourceChannel.type,
      threadId: sourceChannel.threadedNotifications?.extractThread(message.metadata),
    );
    final buf = _debounce[debounceKey];
    if (buf != null) {
      buf.texts.add(message.text);
      buf.attachments.addAll(message.attachments);
      buf.lastMessage = message;
      buf.timer.cancel();
      buf.timer = _startDebounceTimer(debounceKey);
    } else {
      _debounce[debounceKey] = _DebounceBuffer(
        texts: [message.text],
        attachments: [...message.attachments],
        lastMessage: message,
        sourceChannel: sourceChannel,
        timer: _startDebounceTimer(debounceKey),
      );
    }
  }

  /// Cancel all pending timers and drain queues.
  void dispose() {
    _disposed = true;
    for (final buf in _debounce.values) {
      buf.timer.cancel();
    }
    _debounce.clear();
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

  Timer _startDebounceTimer(_DebounceKey debounceKey) {
    return Timer(debounceWindow, () => _flushDebounce(debounceKey));
  }

  void _flushDebounce(_DebounceKey debounceKey) {
    final buf = _debounce.remove(debounceKey);
    if (buf == null || _disposed) return;

    // Coalesce texts into a single message
    final coalescedText = buf.texts.join('\n');
    final entry = _QueueEntry(
      message: ChannelMessage(
        id: buf.lastMessage.id,
        channelType: buf.lastMessage.channelType,
        senderJid: buf.lastMessage.senderJid,
        groupJid: buf.lastMessage.groupJid,
        text: coalescedText,
        timestamp: buf.lastMessage.timestamp,
        mentionedJids: buf.lastMessage.mentionedJids,
        metadata: buf.lastMessage.metadata,
        attachments: buf.attachments,
      ),
      sourceChannel: buf.sourceChannel,
      sessionKey: debounceKey.sessionKey,
      senderJid: debounceKey.senderJid,
    );

    _enqueueEntry(entry);
  }

  void _enqueueEntry(_QueueEntry entry) {
    final queue = _sessionQueues.putIfAbsent(entry.sessionKey, Queue.new);

    if (queue.length >= maxQueueDepth) {
      _log.warning('Queue full for ${entry.sessionKey} — sending busy response');
      _sendBusy(entry.sourceChannel, entry.message);
      return;
    }

    if (maxQueued > 0 && !(_isAdmin?.call(entry.senderJid) ?? false)) {
      final senderCount = queue.where((queued) => queued.senderJid == entry.senderJid).length;
      if (senderCount >= maxQueued) {
        _log.info(
          'Per-sender queue limit reached for ${entry.senderJid} in ${entry.sessionKey} '
          '($senderCount/$maxQueued) — rejecting',
        );
        _sendQueueFull(entry.sourceChannel, entry.message);
        return;
      }
    }

    queue.add(entry);
    _trackFairSender(entry.sessionKey, entry.senderJid);
    _processSession(entry.sessionKey);
  }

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
          final recipientJid = resolveRecipientId(entry.message);
          await _setTyping(entry.sourceChannel, recipientJid, isTyping: true, sessionKey: entry.sessionKey);
          late final String response;
          var skipSend = false;
          try {
            final responseFuture = _dispatcher(
              entry.sessionKey,
              entry.message.text,
              channelType: entry.sourceChannel.type,
              senderJid: entry.message.senderJid,
              senderDisplayName: entry.message.senderDisplayName,
              groupJid: entry.message.groupJid,
              recipientId: recipientJid,
              threadId: entry.sourceChannel.threadedNotifications?.extractThread(entry.message.metadata),
              attachments: entry.message.attachments,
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
            await _setTyping(entry.sourceChannel, recipientJid, isTyping: false, sessionKey: entry.sessionKey);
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
                    sourceMessageIdMetadataKey: entry.message.id,
                    ..._threadMetadata(entry.message),
                    if (entry.message.metadata['messageName'] case final String messageName) 'messageName': messageName,
                    if (entry.message.metadata['messageCreateTime'] case final String createTime)
                      'messageCreateTime': createTime,
                    if (entry.message.metadata['senderDisplayName'] case final String senderDisplayName)
                      'senderDisplayName': senderDisplayName,
                    if (entry.message.metadata['spaceType'] case final String spaceType) 'spaceType': spaceType,
                  },
                  replyToMessageId: entry.message.metadata['messageName'] as String?,
                ),
              );
          for (final chunk in formatted) {
            if (!await _deliverChunk(entry, recipientJid, chunk)) break;
          }
        } on BudgetExhaustedError catch (e) {
          // Budget exhausted — no retry; send a polite rejection.
          _log.warning(
            'Turn blocked for ${entry.sessionKey}: daily token budget exhausted '
            '(${e.tokensUsed}/${e.budget} tokens)',
          );
          try {
            final recipientJid = resolveRecipientId(entry.message);
            await entry.sourceChannel.sendMessage(
              recipientJid,
              ChannelResponse(
                text:
                    'Daily token budget exhausted (${e.tokensUsed}/${e.budget} tokens, 100%). '
                    'New turns are blocked until the daily budget resets. '
                    'An admin can increase the budget via the web dashboard.',
                metadata: _threadMetadata(entry.message),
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
            final recipientJid = resolveRecipientId(entry.message);
            await entry.sourceChannel.sendMessage(
              recipientJid,
              ChannelResponse(
                text: 'Sorry, I was unable to process your message. Please try again later.',
                metadata: _threadMetadata(entry.message),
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
  Future<bool> _deliverChunk(_QueueEntry entry, String recipientJid, ChannelResponse chunk) async {
    for (var attempt = 1; ; attempt++) {
      try {
        await entry.sourceChannel.sendMessage(recipientJid, chunk);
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

  Future<void> _setTyping(
    Channel channel,
    String recipientJid, {
    required bool isTyping,
    required String sessionKey,
  }) async {
    try {
      final operation = isTyping ? channel.startTyping(recipientJid) : channel.stopTyping(recipientJid);
      await operation.timeout(_typingOperationTimeout);
    } catch (error, stackTrace) {
      _log.warning('Failed to ${isTyping ? 'start' : 'stop'} typing for $sessionKey', error, stackTrace);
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
    return {threadIdMetadataKey: ?threadId};
  }
}

class _DebounceBuffer {
  final List<String> texts;
  final List<ChannelAttachment> attachments;
  ChannelMessage lastMessage;
  final Channel sourceChannel;
  Timer timer;

  new({
    required this.texts,
    required this.attachments,
    required this.lastMessage,
    required this.sourceChannel,
    required this.timer,
  });
}
