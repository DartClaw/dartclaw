part of 'dartclaw_event.dart';

/// Fired once per content classification that produced no label, whether the
/// content was blocked or passed unscanned.
///
/// Carries no error detail: the classifier's output can echo the untrusted
/// content, and this event reaches alert channels. The full error is in the
/// server log only.
final class ContentClassifierFailureEvent extends DartclawEvent {
  /// The provider the content classifier runs on.
  final String providerId;

  /// Why the classification produced no label.
  final ContentClassifierFailureReason reason;

  /// Whether the content was blocked, else it passed unscanned under `guards.content.fail_open`.
  final bool blocked;

  @override
  /// When the classification failed.
  final DateTime timestamp;

  /// Creates a classification-failure event.
  new({required this.providerId, required this.reason, required this.blocked, required this.timestamp});

  @override
  String toString() =>
      'ContentClassifierFailureEvent(provider: $providerId, reason: ${reason.wireName}, blocked: $blocked)';
}
