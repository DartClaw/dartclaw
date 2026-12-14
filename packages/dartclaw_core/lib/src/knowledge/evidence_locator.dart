/// The stable identity of one record within an evidence source.
final class EvidenceLocator {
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
