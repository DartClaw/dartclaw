import 'package:collection/collection.dart';

/// A normalized, immutable set of domains.
final class DomainLabels {
  /// The reserved label visible to every resolved reader.
  static const publicLabel = 'public';

  /// An empty set, distinct from an omitted set.
  static const empty = DomainLabels._([]);

  static const _equality = ListEquality<String>();
  static final _invalidCharacter = RegExp(r'[^a-z0-9_-]');

  /// The labels in sorted order.
  final List<String> values;

  const new _(this.values);

  /// Parses a list of labels, trimming, lowercasing, and deduplicating them.
  ///
  /// Throws [FormatException] naming [field] if the list or a label is invalid.
  factory parse(Object? value, {required String field}) {
    if (value is! List) {
      throw FormatException('$field must be a list of domain labels, got "$value".');
    }
    final labels = <String>{};
    for (final label in value) {
      if (label is! String) {
        throw FormatException('$field contains a non-string domain label "$label".');
      }
      final normalized = label.trim().toLowerCase();
      if (normalized.isEmpty || _invalidCharacter.hasMatch(normalized)) {
        throw FormatException('$field contains an invalid domain label "$label".');
      }
      labels.add(normalized);
    }
    return labels.isEmpty ? empty : DomainLabels._(List.unmodifiable(labels.toList()..sort()));
  }

  @override
  bool operator ==(Object other) => other is DomainLabels && _equality.equals(values, other.values);

  @override
  int get hashCode => _equality.hash(values);
}
