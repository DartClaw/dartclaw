import 'package:dartclaw_kernel/dartclaw_kernel.dart';

/// Configurable [ContentClassifier] fake.
///
/// Returns [result] for every classification, throws [error] when set (a
/// `ContentClassifierFailure` for a reason code), or throws a fixed untyped
/// exception when [shouldThrow] is set, so tests can exercise the fail-open and
/// fail-closed guard paths and each reason code. All three fields are mutable
/// so a test can flip behavior between calls.
///
/// [callCount], [lastContent] and [lastTimeout] record what reached the
/// classifier, so a test can assert that a path classified nothing at all
/// rather than only asserting the outcome.
class FakeContentClassifier implements ContentClassifier {
  /// Classification returned when neither [error] nor [shouldThrow] is set.
  String result;

  /// When true, [classify] throws an untyped exception instead of returning [result].
  bool shouldThrow;

  /// When set, [classify] throws it; takes precedence over [shouldThrow].
  Exception? error;

  /// Number of [classify] calls received.
  var callCount = 0;

  /// Content passed to the most recent [classify] call, or null if never called.
  String? lastContent;

  /// Timeout passed to the most recent [classify] call, or null if never called.
  Duration? lastTimeout;

  new({this.result = 'safe', this.shouldThrow = false, this.error});

  @override
  Future<String> classify(String content, {Duration timeout = const Duration(seconds: 15)}) async {
    callCount++;
    lastContent = content;
    lastTimeout = timeout;
    if (error case final error?) throw error;
    if (shouldThrow) throw Exception('Classification error');
    return result;
  }
}
