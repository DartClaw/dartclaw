/// Abstract interface for content classification at agent boundaries.
///
/// Implementations classify text content into safety categories:
/// `safe`, `prompt_injection`, `harmful_content`, `exfiltration_attempt`.
abstract interface class ContentClassifier {
  /// Classify [content] into a safety category.
  ///
  /// Returns one of: `safe`, `prompt_injection`, `harmful_content`,
  /// `exfiltration_attempt`.
  ///
  /// Throws on error or timeout, preferably a [ContentClassifierFailure];
  /// `ContentScan` owns the fail policy — do not swallow the failure here.
  Future<String> classify(String content, {Duration timeout});
}

/// Why a content classification produced no label.
///
/// [wireName] is the stable reason code reported outside the process (the
/// failure text returned to an agent, events, health), so it never carries
/// error detail.
enum ContentClassifierFailureReason {
  /// The classification did not finish within its timeout.
  timeout('timeout'),

  /// The classifier process exited non-zero.
  exitNonzero('exit_nonzero'),

  /// The answer was not one of the four labels; this failure always blocks.
  invalidLabel('invalid_label'),

  /// The classifier process could not be started.
  spawn('spawn'),

  /// The per-classification environment could not be built.
  environment('environment'),

  /// The classifier threw something other than a [ContentClassifierFailure].
  ///
  /// Assigned only by `ContentScan`; a classifier never throws it.
  unexpected('unexpected');

  /// Stable reason code.
  final String wireName;

  new(this.wireName);
}

/// A classification that produced no label, with its reason code and the full error.
///
/// [detail] may echo the classification prompt and so the untrusted content;
/// it belongs in the server log and the outcome observer only, never in text
/// returned to an agent.
final class ContentClassifierFailure implements Exception {
  /// Reason code.
  final ContentClassifierFailureReason reason;

  /// The full error, for the server log.
  final String detail;

  /// Creates a failure.
  const new(this.reason, this.detail);

  @override
  String toString() => 'ContentClassifierFailure(${reason.wireName}): $detail';
}
