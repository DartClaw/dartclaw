import 'dart:convert';

import 'package:logging/logging.dart';

import 'agent_text_scrub.dart';
import 'content_classifier.dart';
import 'content_guard.dart' show truncateUtf8Bytes;

/// Outcome of a [ContentScan.evaluate] call.
///
/// The verdict is data, not a message: each call site formats its own user-facing
/// wording from [classification] or [failureReason], so the scan stays the single
/// place the fail policy is decided without owning three message contracts.
final class ContentScanVerdict {
  /// Whether the content must not reach the agent.
  final bool blocked;

  /// Classifier label when the content was scored unsafe, else null.
  final String? classification;

  /// Reason code of a classifier failure, else null.
  ///
  /// Set on both the fail-closed block and the fail-open pass. It is the
  /// [ContentClassifierFailureReason.wireName] alone, because call sites return
  /// it to the agent and the failure detail can echo the untrusted content.
  final String? failureReason;

  /// The span the classifier saw — the input truncated to the byte cap.
  ///
  /// Call sites that return content to an agent return exactly this, so no
  /// unscanned byte is forwarded.
  final String scannedText;

  /// Creates a verdict.
  const new({required this.blocked, required this.scannedText, this.classification, this.failureReason});
}

/// What one classifier call produced, reported to [ContentScan.onOutcome].
sealed class ContentClassificationOutcome {
  const new();
}

/// The classifier returned one of the four labels, `safe` or not.
final class ContentClassificationPassed extends ContentClassificationOutcome {
  /// The label the classifier returned.
  final String label;

  /// Creates a passed outcome.
  const new(this.label);
}

/// The classifier produced no label.
final class ContentClassificationFailed extends ContentClassificationOutcome {
  /// Reason code.
  final ContentClassifierFailureReason reason;

  /// The full error; may echo the untrusted content, so it never reaches an agent.
  final String detail;

  /// Whether the content was blocked, else it passed unscanned under `failOpen`.
  final bool blocked;

  /// Creates a failed outcome.
  const new({required this.reason, required this.detail, required this.blocked});
}

/// The one place a content classification and its fail policy are decided.
///
/// Owns the truncate → classify → fail-policy sequence for every scanning call
/// site (`ContentGuard`, `web_fetch`, and outbound MCP results from `public`
/// servers). [failOpen] is the only input deciding whether a classifier failure
/// passes or blocks; it defaults to `false`, so a construction that bypasses
/// wiring fails closed. A [ContentClassifierFailureReason.invalidLabel]
/// failure blocks whatever [failOpen] says, because a broken output contract
/// is not an outage to ride through.
final class ContentScan {
  static final _log = Logger('ContentScan');

  /// Upper bound on the failure detail in the warning log line, in UTF-8 bytes.
  ///
  /// The tail is kept because a CLI prints its real error last.
  static const _logDetailTailBytes = 4 * 1024;

  final ContentClassifier _classifier;

  /// Maximum UTF-8 payload size sent to the classifier.
  final int maxContentBytes;

  /// Timeout for the classifier call.
  final Duration timeout;

  /// Whether classifier failures pass instead of block.
  final bool failOpen;

  /// Receives exactly one outcome per classifier call, after its verdict is decided.
  ///
  /// Empty content reaches no classifier and reports nothing. An observer that
  /// throws propagates out of [evaluate]; it is never recorded as a
  /// classification failure.
  final void Function(ContentClassificationOutcome outcome)? onOutcome;

  /// Creates a scan over a concrete [ContentClassifier].
  new({
    required ContentClassifier classifier,
    this.maxContentBytes = 50 * 1024,
    this.timeout = const Duration(seconds: 15),
    this.failOpen = false,
    this.onOutcome,
  }) : _classifier = classifier;

  /// Whether [text] is longer than [maxContentBytes] in UTF-8 bytes.
  ///
  /// Invokes no classifier. Call sites that deny rather than prefix-scan
  /// oversize content query this before [evaluate].
  bool exceedsCap(String text) => utf8.encode(text).length > maxContentBytes;

  /// Classifies at most [maxContentBytes] of [content] and applies the fail policy.
  ///
  /// Empty content passes without reaching the classifier.
  Future<ContentScanVerdict> evaluate(String content) async {
    if (content.isEmpty) return const ContentScanVerdict(blocked: false, scannedText: '');

    final scanned = truncateUtf8Bytes(content, maxContentBytes);
    final outcome = await _classify(scanned);
    final verdict = switch (outcome) {
      ContentClassificationPassed(label: 'safe') => ContentScanVerdict(blocked: false, scannedText: scanned),
      ContentClassificationPassed(:final label) => _blockedAs(label, scanned),
      final ContentClassificationFailed failure => _failed(failure, scanned),
    };
    onOutcome?.call(outcome);
    return verdict;
  }

  Future<ContentClassificationOutcome> _classify(String scanned) async {
    try {
      return ContentClassificationPassed(await _classifier.classify(scanned, timeout: timeout));
    } on ContentClassifierFailure catch (failure) {
      return _failure(failure.reason, failure.detail);
    } catch (error) {
      return _failure(ContentClassifierFailureReason.unexpected, '$error');
    }
  }

  ContentClassificationFailed _failure(ContentClassifierFailureReason reason, String detail) =>
      ContentClassificationFailed(
        reason: reason,
        detail: detail,
        blocked: reason == ContentClassifierFailureReason.invalidLabel || !failOpen,
      );

  ContentScanVerdict _blockedAs(String label, String scanned) {
    _log.warning('Content blocked: classification=$label');
    return ContentScanVerdict(blocked: true, scannedText: scanned, classification: label);
  }

  ContentScanVerdict _failed(ContentClassificationFailed failure, String scanned) {
    final ContentClassificationFailed(:reason, :detail, :blocked) = failure;
    // Untrusted CLI and model text: one line, no terminal escapes, never cut by the scrubber.
    final logged = _tailUtf8Bytes(scrubAgentReportedText(detail, maxLength: detail.length), _logDetailTailBytes);
    _log.warning(
      'Content classification failed (${blocked ? 'fail-closed' : 'fail-open'}): ${reason.wireName}: $logged',
    );
    return ContentScanVerdict(blocked: blocked, scannedText: scanned, failureReason: reason.wireName);
  }
}

/// The last [maxBytes] UTF-8 bytes of [text], never starting inside a multi-byte sequence.
String _tailUtf8Bytes(String text, int maxBytes) {
  final encoded = utf8.encode(text);
  if (encoded.length <= maxBytes) return text;
  var start = encoded.length - maxBytes;
  // Skip continuation bytes (10xxxxxx) so the tail starts on a code point.
  while (start < encoded.length && encoded[start] & 0xC0 == 0x80) {
    start++;
  }
  return utf8.decode(encoded.sublist(start));
}
