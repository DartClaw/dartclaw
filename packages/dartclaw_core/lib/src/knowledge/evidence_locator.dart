/// The stable identity of one record within an evidence source.
final class EvidenceLocator {
  /// Leaves room in a PostgreSQL B-tree entry for the vector key and tuple header.
  /// The escaped public form is ASCII, so its character count is its byte count.
  static const maxBytes = 2048;

  /// Use the feed's native channel ID grammar. Historical free-form sources
  /// (such as "slack:eng") have ordinary append and snapshot semantics.
  static final slackChannelId = RegExp(r'^[CG][A-Z0-9]+$');
  static bool hostedSlack(String source) => source.startsWith('slack:') && slackChannelId.hasMatch(source.substring(6));

  void validateSize() {
    if (toString().length > maxBytes) throw const FormatException('evidence locator exceeds $maxBytes bytes');
  }

  /// Creates a locator from the two non-empty identity components.
  const new(this.source, this.externalId) : assert(source != ''), assert(externalId != '');

  /// The source identifier.
  final String source;

  /// The source's identifier for the record.
  final String externalId;

  /// Parses the canonical locator, returning null for any other representation.
  static EvidenceLocator? tryParse(String value) {
    final parts = value.split(':');
    if (parts.length != 3 || parts[0] != 'evidence' || parts[1].isEmpty || parts[2].isEmpty) return null;
    try {
      final locator = EvidenceLocator(Uri.decodeComponent(parts[1]), Uri.decodeComponent(parts[2]));
      return locator.toString() == value ? locator : null;
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  @override
  String toString() => 'evidence:${Uri.encodeComponent(source)}:${Uri.encodeComponent(externalId)}';
}
