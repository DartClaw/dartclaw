import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'evidence_locator.dart';

/// Validated evidence content, identified within a drop by [externalId].
final class EvidenceRecordInput {
  /// Builds an input from its source-provided fields.
  const new({
    required this.externalId,
    required this.body,
    required this.url,
    required this.author,
    required this.createdAt,
    this.title,
    this.domains = DomainLabels.empty,
    this.metadata = const {},
  });

  /// Stable identity supplied by the source.
  final String externalId;

  /// Optional source title.
  final String? title;

  /// Original third-party text.
  final String body;

  /// Original HTTP or HTTPS location.
  final String url;

  /// Original author attribution.
  final String author;

  /// The source item's time.
  final DateTime createdAt;

  /// Labels on this item, independent of inbox defaults.
  final DomainLabels domains;

  /// A JSON-encodable object supplied by the source.
  final Map<String, Object?> metadata;
}

/// One live record returned by a visibility-checked locator lookup.
typedef EvidenceRecord = ({
  EvidenceLocator locator,
  String? title,
  String body,
  String url,
  String author,
  DateTime createdAt,
  DomainLabels domains,
});
