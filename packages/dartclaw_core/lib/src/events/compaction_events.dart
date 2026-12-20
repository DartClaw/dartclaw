part of 'dartclaw_event.dart';

/// Intermediate sealed type for compaction lifecycle events.
sealed class CompactionLifecycleEvent extends DartclawEvent {
  /// The host session that owns the active provider context.
  final String sessionId;

  final String? contextId;

  /// Trigger source: `"auto"` or `"manual"`.
  final String trigger;

  @override
  final DateTime timestamp;

  /// Creates a compaction lifecycle event.
  new({required this.sessionId, required this.trigger, required this.timestamp, this.contextId});
}

/// The provider has signaled that compaction is starting.
// NOT_ALERTABLE: lifecycle telemetry — surfaced via SSE only
final class CompactionStartingEvent extends CompactionLifecycleEvent {
  new({required super.sessionId, required super.trigger, required super.timestamp, super.contextId});

  @override
  String toString() => 'CompactionStartingEvent(session: $sessionId, trigger: $trigger)';
}

/// Provider-confirmed boundary for the active context.
final class CompactionCompletedEvent extends CompactionLifecycleEvent {
  /// Token count before compaction, from `compact_boundary`. May be null if
  /// the wire format omits `pre_tokens`.
  final int? preTokens;

  final int? postTokens;
  final String? taskId;

  new({
    required super.sessionId,
    required super.trigger,
    required super.timestamp,
    super.contextId,
    this.preTokens,
    this.postTokens,
    this.taskId,
  });

  @override
  String toString() => 'CompactionCompletedEvent(session: $sessionId, trigger: $trigger, preTokens: $preTokens)';
}

/// Outcome of an automatic observation attempt, with no captured text.
final class CompactionCaptureEvent extends CompactionLifecycleEvent {
  final CompactionCaptureStatus status;
  new({
    required super.sessionId,
    required super.contextId,
    required super.trigger,
    required super.timestamp,
    required this.status,
  });
}

enum CompactionCaptureStatus { saved, unavailable, skipped, failed }
