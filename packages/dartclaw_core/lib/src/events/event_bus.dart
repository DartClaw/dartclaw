import 'dart:async';

import 'package:logging/logging.dart';

import 'dartclaw_event.dart';

/// Lightweight typed event bus using a broadcast [StreamController].
///
/// Events are fire-and-forget — if no listener is subscribed, the event is
/// silently dropped (broadcast stream semantics). Subscriber exceptions do
/// not propagate to [fire] callers.
class EventBus {
  final _controller = StreamController<DartclawEvent>.broadcast();
  bool _disposed = false;

  static final _log = Logger('EventBus');

  /// Returns a filtered stream of events matching type [T].
  Stream<T> on<T extends DartclawEvent>() => _controller.stream.where((e) => e is T).cast<T>();

  static final _pendingKey = Object();

  /// Publishes [fireAfterCommit] notifications in order on commit. A rollback discards them.
  static Future<T> publishAfterCommit<T>(Future<T> Function() transaction) async {
    final pending = _PendingEvents();
    try {
      final result = await runZoned(transaction, zoneValues: {_pendingKey: pending});
      for (final (bus, event) in pending.events) {
        bus.fire(event);
      }
      return result;
    } finally {
      // Callbacks created inside the transaction can outlive it and retain their zone.
      pending.active = false;
      pending.events.clear();
    }
  }

  /// Defers a persistence notification until [publishAfterCommit] succeeds, or fires it immediately outside one.
  void fireAfterCommit(DartclawEvent event) {
    final pending = Zone.current[_pendingKey] as _PendingEvents?;
    if (pending != null && pending.active) {
      pending.events.add((this, event));
    } else {
      fire(event);
    }
  }

  /// Fires an event to all current subscribers.
  ///
  /// If the bus has been disposed, logs a warning and returns (no exception).
  void fire(DartclawEvent event) {
    if (_disposed) {
      _log.warning('fire() called after dispose — event dropped: $event');
      return;
    }
    runZonedGuarded(() => _controller.add(event), (error, stack) {
      _log.severe('Subscriber threw during ${event.runtimeType}', error, stack);
    });
  }

  /// Closes the underlying stream controller.
  Future<void> dispose() async {
    _disposed = true;
    await _controller.close();
  }

  /// Whether [dispose] has been called.
  bool get isDisposed => _disposed;
}

final class _PendingEvents {
  final events = <(EventBus, DartclawEvent)>[];
  bool active = true;
}
