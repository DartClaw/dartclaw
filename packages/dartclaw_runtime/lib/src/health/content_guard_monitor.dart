import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

/// The single writer of the content guard's health row and the only producer
/// of [ContentClassifierFailureEvent].
///
/// Receives every classification outcome as `ContentScan.onOutcome`. It keeps
/// the provider id, timestamps, a counter and a reason code only: the row is
/// served on unauthenticated `/health` and the event reaches alert channels,
/// while the failure detail can echo the untrusted content. The row lives in
/// memory and starts empty on restart.
final class ContentGuardMonitor {
  final String _providerId;
  final EventBus _eventBus;
  final DateTime Function() _now;

  DateTime? _lastPassAt;
  DateTime? _lastFailureAt;
  ContentClassifierFailureReason? _lastFailureReason;
  int _consecutiveFailures = 0;

  /// Creates a monitor for the classifier on [providerId], firing failures on [eventBus].
  new({required String providerId, required EventBus eventBus, DateTime Function()? now})
    : _providerId = providerId,
      _eventBus = eventBus,
      _now = now ?? DateTime.now;

  /// Records one classification outcome.
  ///
  /// A label of any kind is a pass and resets the failure count; a failure
  /// counts and fires one event. `ContentScan.evaluate` propagates a throw from
  /// here, so this does nothing that can fail.
  void record(ContentClassificationOutcome outcome) {
    final at = _now();
    switch (outcome) {
      case ContentClassificationPassed():
        _lastPassAt = at;
        _consecutiveFailures = 0;
      case ContentClassificationFailed(:final reason, :final blocked):
        _lastFailureAt = at;
        _lastFailureReason = reason;
        _consecutiveFailures++;
        _eventBus.fire(
          ContentClassifierFailureEvent(providerId: _providerId, reason: reason, blocked: blocked, timestamp: at),
        );
    }
  }

  /// A JSON-serializable row with ISO-8601 UTC timestamps; absent keys mean "never".
  Map<String, dynamic> get status => {
    'provider': _providerId,
    if (_lastPassAt case final passedAt?) 'last_pass_at': _iso(passedAt),
    if (_lastFailureAt case final failedAt?) 'last_failure_at': _iso(failedAt),
    'consecutive_failures': _consecutiveFailures,
    if (_lastFailureReason case final reason?) 'last_failure_reason': reason.wireName,
  };

  static String _iso(DateTime time) => time.toUtc().toIso8601String();
}
