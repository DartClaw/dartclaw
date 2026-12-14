import 'package:dartclaw_kernel/dartclaw_kernel.dart';

// DatabaseBackend exchanges scalar values only.
abstract final class PostgresDomainLabels {
  static const placeholder = '?::text[]';

  // PostgreSQL interprets an unquoted null label as a null array element.
  static String parameter(DomainLabels labels) => '{${labels.values.map((label) => '"$label"').join(',')}}';

  static String projection(String column) => "array_to_string($column, ',')";

  static String overlap(String column) => '$column && $placeholder';

  static DomainLabels decode(String value) =>
      value.isEmpty ? DomainLabels.empty : DomainLabels.parse(value.split(','), field: 'domains');
}
