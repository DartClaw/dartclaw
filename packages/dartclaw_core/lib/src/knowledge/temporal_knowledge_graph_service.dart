import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show tryParseIsoInstant;

import '../storage/postgres_domain_labels.dart';
import 'knowledge_fact_search.dart';
import 'known_systems.dart';

/// Stores and queries time-bounded operational facts.
class TemporalKnowledgeGraphService {
  final DatabaseBackend _backend;
  final KnowledgeFactSearch _factSearch;

  static final _factColumns =
      'id, entity, predicate, value, valid_from, valid_to, source, owner, invalidated_at, invalidation_reason, '
      '${PostgresDomainLabels.projection('domains')} AS domains';
  // Match a literal entity at word boundaries. Test containment before evaluating the escaped pattern.
  static const _entityInQuestion = r'''CASE WHEN position(entity IN ?::text) > 0 THEN
      ?::text ~ ('(^|[^[:word:]])' || regexp_replace(entity, '([[:punct:]])', '\\\1', 'g') || '($|[^[:word:]])')
      ELSE false END''';

  /// Creates the service against a prepared task [backend].
  new(this._backend, {KnowledgeFactSearch factSearch = const SubstringFactSearch()}) : _factSearch = factSearch;

  /// Stores a source-linked temporal fact and returns its row id.
  Future<int> addFact({
    required String entity,
    required String predicate,
    required String value,
    required String validFrom,
    String? validTo,
    required String source,
    String? owner,
    DomainLabels domains = DomainLabels.empty,
  }) async {
    final normalizedEntity = normalizeKnowledgeEntity(entity);
    final normalizedPredicate = _required(predicate, 'predicate');
    final normalizedValue = _required(value, 'value');
    final normalizedSource = _required(source, 'source');
    final normalizedOwner = owner == null || owner.trim().isEmpty ? null : owner.trim();
    final from = _parseIso(validFrom, 'valid_from');
    final to = validTo == null || validTo.trim().isEmpty ? null : _parseIso(validTo, 'valid_to');
    if (to != null && to.isBefore(from)) {
      throw ArgumentError('valid_to must not be before valid_from');
    }

    final rows = await _backend.query(
      '''
      INSERT INTO kg_facts(entity, predicate, value, valid_from, valid_to, source, owner, domains)
      VALUES (?, ?, ?, ?, ?, ?, ?, ${PostgresDomainLabels.placeholder})
      RETURNING id
      ''',
      [
        normalizedEntity,
        normalizedPredicate,
        normalizedValue,
        _isoUtc(from),
        to == null ? null : _isoUtc(to),
        normalizedSource,
        normalizedOwner,
        PostgresDomainLabels.parameter(domains),
      ],
    );
    return rows.single['id'] as int;
  }

  /// Returns facts for [entity] and optional [predicate] that are valid at [asOf], defaulting to now.
  ///
  /// A supplied [anyLabelOf] requires at least one matching label.
  Future<List<KnowledgeFact>> query({
    required String entity,
    String? predicate,
    String? asOf,
    bool includeInvalidated = false,
    DomainLabels? anyLabelOf,
  }) async {
    final instant = asOf == null || asOf.trim().isEmpty ? DateTime.timestamp() : parseAsOf(asOf);
    final (where, args) = _entityPredicateFilter(entity, predicate, anyLabelOf);
    final facts = await _selectFacts('WHERE ${where.join(' AND ')} ORDER BY valid_from DESC, id DESC', args);
    return facts.where((fact) => isValidAt(fact, instant, includeInvalidated: includeInvalidated)).toList();
  }

  /// Matches entity names inside a question, admitting labels before ranking.
  /// Facts effective at [asOf] (default now) fill [limit] first. History fills any remaining rows.
  Future<List<KnowledgeFact>> researchFacts(
    String question, {
    required int limit,
    DomainLabels? anyLabelOf,
    DateTime? asOf,
  }) async {
    if (limit < 1) return const [];
    final normalized = normalizeKnowledgeEntity(question);
    return _selectFacts(
      '''
      WHERE $_entityInQuestion
      ${anyLabelOf == null ? '' : 'AND ${PostgresDomainLabels.overlap('domains')}'}
      ORDER BY (valid_from::timestamptz <= ?::timestamptz
                AND (valid_to IS NULL OR valid_to::timestamptz >= ?::timestamptz)
                AND (invalidated_at IS NULL OR invalidated_at::timestamptz > ?::timestamptz)) DESC,
               char_length(entity) DESC, valid_from::timestamptz DESC, id DESC
      LIMIT ?
      ''',
      [
        normalized,
        normalized,
        if (anyLabelOf != null) PostgresDomainLabels.parameter(anyLabelOf),
        ...List.filled(3, _isoUtc(asOf ?? DateTime.timestamp())),
        limit,
      ],
    );
  }

  Future<List<KnowledgeFact>> _selectFacts(String clauses, List<Object?> args) async =>
      (await _backend.query('SELECT $_factColumns FROM kg_facts $clauses', args)).map(KnowledgeFact.fromRow).toList();

  /// Returns facts across every entity, optionally filtered by [asOf] and [search].
  Future<List<KnowledgeFact>> allFacts({String? asOf, String? search, int? limit}) async {
    if (limit != null && limit < 1) {
      return const [];
    }
    final instant = asOf == null || asOf.trim().isEmpty ? null : parseAsOf(asOf);
    final where = <String>[];
    final args = <Object?>[];
    final searchPredicate = _factSearch.predicate(search ?? '');
    if (searchPredicate != null) {
      where.add(searchPredicate.sql);
      args.addAll(searchPredicate.args);
    }
    final sqlLimit = instant == null ? limit : null;
    if (sqlLimit != null) {
      args.add(sqlLimit);
    }
    final facts = await _selectFacts('''
          ${where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}'}
          ORDER BY entity ASC, valid_from ASC, id ASC
          ${sqlLimit == null ? '' : 'LIMIT ?'}
          ''', args);
    if (instant == null) {
      return facts;
    }
    final filtered = facts.where((fact) => isValidAt(fact, instant, includeInvalidated: false));
    return limit == null ? filtered.toList() : filtered.take(limit).toList();
  }

  /// Parses an `as_of` date or timestamp using the graph's query semantics.
  DateTime parseAsOf(String asOf) => _parseIso(asOf, 'as_of');

  /// Returns facts for [entity] in chronological order, requiring label overlap
  /// when [anyLabelOf] is supplied.
  Future<List<KnowledgeFact>> timeline({required String entity, String? predicate, DomainLabels? anyLabelOf}) async {
    final (where, args) = _entityPredicateFilter(entity, predicate, anyLabelOf);
    return _selectFacts('WHERE ${where.join(' AND ')} ORDER BY valid_from ASC, id ASC', args);
  }

  (List<String>, List<Object?>) _entityPredicateFilter(String entity, String? predicate, DomainLabels? anyLabelOf) {
    final where = <String>['entity = ?'];
    final args = <Object?>[normalizeKnowledgeEntity(entity)];
    if (predicate != null && predicate.trim().isNotEmpty) {
      where.add('predicate = ?');
      args.add(predicate.trim());
    }
    if (anyLabelOf != null) {
      where.add(PostgresDomainLabels.overlap('domains'));
      args.add(PostgresDomainLabels.parameter(anyLabelOf));
    }
    return (where, args);
  }

  /// Marks a fact invalidated while preserving the original row.
  Future<bool> invalidate({required int id, required String invalidatedAt, required String reason}) async {
    final instant = _parseIso(invalidatedAt, 'invalidated_at');
    final normalizedReason = _required(reason, 'reason');
    final iso = _isoUtc(instant);
    final existing = await _backend.query('SELECT valid_from FROM kg_facts WHERE id = ?', [id]);
    if (existing.isEmpty) return false;
    final validFrom = _parseIso(existing.first['valid_from'] as String, 'valid_from');
    if (instant.isBefore(validFrom)) {
      throw ArgumentError('invalidated_at must not be before valid_from');
    }
    final changed = await _backend.execute(
      '''
      UPDATE kg_facts
      SET invalidated_at = ?,
          invalidation_reason = ?,
          valid_to = CASE WHEN valid_to IS NULL OR valid_to > ? THEN ? ELSE valid_to END
      WHERE id = ?
      ''',
      [iso, normalizedReason, iso, iso, id],
    );
    return changed > 0;
  }

  /// Returns the owner principal for [id], or `null` for legacy/system-owned rows.
  Future<String?> ownerForFact(int id) async {
    final rows = await _backend.query('SELECT owner FROM kg_facts WHERE id = ?', [id]);
    if (rows.isEmpty) return null;
    return rows.first['owner'] as String?;
  }

  /// Returns the fact identified by [id], including preserved invalidated facts.
  /// When [anyLabelOf] is supplied, the fact must have an overlapping label.
  Future<KnowledgeFact?> factById(int id, {DomainLabels? anyLabelOf}) async {
    final facts = await _selectFacts(
      'WHERE id = ?${anyLabelOf == null ? '' : ' AND ${PostgresDomainLabels.overlap('domains')}'} LIMIT 1',
      [id, if (anyLabelOf != null) PostgresDomainLabels.parameter(anyLabelOf)],
    );
    return facts.firstOrNull;
  }

  /// Whether a fact row with [id] exists, requiring label overlap when [anyLabelOf] is supplied.
  Future<bool> factExists(int id, {DomainLabels? anyLabelOf}) async {
    return (await _backend.query(
      'SELECT 1 FROM kg_facts WHERE id = ?'
      '${anyLabelOf == null ? '' : ' AND ${PostgresDomainLabels.overlap('domains')}'} LIMIT 1',
      [id, if (anyLabelOf != null) PostgresDomainLabels.parameter(anyLabelOf)],
    )).isNotEmpty;
  }

  /// Finds open facts that disagree with an incoming value, requiring label
  /// overlap when [anyLabelOf] is supplied.
  Future<List<KnowledgeContradiction>> contradictions({
    required String entity,
    required String predicate,
    required String value,
    DomainLabels? anyLabelOf,
  }) async {
    final (where, args) = _entityPredicateFilter(entity, _required(predicate, 'predicate'), anyLabelOf);
    final normalizedValue = _required(value, 'value');
    where.addAll(['value <> ?', 'invalidated_at IS NULL', 'valid_to IS NULL']);
    args.add(normalizedValue);
    final facts = await _selectFacts('WHERE ${where.join(' AND ')} ORDER BY id DESC', args);
    return [for (final fact in facts) KnowledgeContradiction(existing: fact, incomingValue: normalizedValue)];
  }

  /// Finds open fact pairs with the same entity and predicate but different values.
  Future<List<KnowledgeContradiction>> openContradictions() async {
    return (await _backend.query('''
          SELECT a.id, a.entity, a.predicate, a.value, a.valid_from, a.valid_to, a.source, a.owner, a.invalidated_at,
                 a.invalidation_reason, ${PostgresDomainLabels.projection('a.domains')} AS domains,
                 b.value AS incoming_value
          FROM kg_facts a
          JOIN kg_facts b
            ON a.entity = b.entity
           AND a.predicate = b.predicate
           AND a.value <> b.value
           AND a.id < b.id
          WHERE a.invalidated_at IS NULL
            AND b.invalidated_at IS NULL
            AND a.valid_to IS NULL
            AND b.valid_to IS NULL
          ORDER BY a.entity, a.predicate, a.id
          '''))
        .map(
          (row) => KnowledgeContradiction(
            existing: KnowledgeFact.fromRow(row),
            incomingValue: row['incoming_value'] as String,
          ),
        )
        .toList();
  }

  static DateTime _parseIso(String value, String field) =>
      tryParseIsoInstant(value) ?? (throw ArgumentError('$field must be an ISO-8601 date or timestamp'));

  static String _isoUtc(DateTime value) => value.toUtc().toIso8601String();

  /// Applies the same inclusive end and exclusive invalidation rules as a graph query.
  static bool isValidAt(KnowledgeFact fact, DateTime instant, {bool includeInvalidated = false}) {
    final asOf = instant.toUtc();
    if (_parseIso(fact.validFrom, 'valid_from').isAfter(asOf)) {
      return false;
    }
    final validTo = fact.validTo;
    if (validTo != null && _parseIso(validTo, 'valid_to').isBefore(asOf)) {
      return false;
    }
    final invalidatedAt = fact.invalidatedAt;
    if (!includeInvalidated && invalidatedAt != null && !_parseIso(invalidatedAt, 'invalidated_at').isAfter(asOf)) {
      return false;
    }
    return true;
  }

  static String _required(String value, String field) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) throw ArgumentError('$field must not be empty');
    return trimmed;
  }
}

/// A time-bounded fact returned by the temporal knowledge graph.
class const KnowledgeFact({
  /// Stable database row id.
  required final int id,

  /// Normalized entity name.
  required final String entity,

  /// Predicate being asserted for [entity].
  required final String predicate,

  /// Stored fact value.
  required final String value,

  /// Inclusive ISO-8601 validity start.
  required final String validFrom,

  /// Inclusive ISO-8601 validity end, or null for open-ended facts.
  final String? validTo,

  /// Source material that supports the fact.
  required final String source,

  /// Principal that owns the fact, or null for legacy/system-owned facts.
  final String? owner,

  /// ISO-8601 invalidation timestamp, when invalidated.
  final String? invalidatedAt,

  /// Operator or agent-visible invalidation reason.
  final String? invalidationReason,

  /// The fact's normalized labels, omitted from the public tool result.
  final DomainLabels domains = DomainLabels.empty,
}) {
  /// Hydrates a fact from a database result row.
  factory fromRow(Map<String, Object?> row) => KnowledgeFact(
    id: row['id'] as int,
    entity: row['entity'] as String,
    predicate: row['predicate'] as String,
    value: row['value'] as String,
    validFrom: row['valid_from'] as String,
    validTo: row['valid_to'] as String?,
    source: row['source'] as String,
    owner: row['owner'] as String?,
    invalidatedAt: row['invalidated_at'] as String?,
    invalidationReason: row['invalidation_reason'] as String?,
    domains: PostgresDomainLabels.decode(row['domains'] as String),
  );

  /// Converts the fact to the MCP/tool JSON shape.
  Map<String, Object?> toJson() => {
    'id': id,
    'entity': entity,
    'predicate': predicate,
    'value': value,
    'valid_from': validFrom,
    if (validTo != null) 'valid_to': validTo,
    'source': source,
    if (owner != null) 'owner': owner,
    if (invalidatedAt != null) 'invalidated_at': invalidatedAt,
    if (invalidationReason != null) 'invalidation_reason': invalidationReason,
  };

  /// Converts the fact to a memory-search-compatible result.
  MemorySearchResult toSearchResult() =>
      MemorySearchResult(text: '$entity $predicate $value', source: source, category: 'knowledge graph', score: -500.0);
}

/// A conflicting open fact detected before inserting an incoming fact.
class const KnowledgeContradiction({
  /// Existing fact that conflicts with [incomingValue].
  required final KnowledgeFact existing,

  /// Incoming value that would conflict with [existing].
  required final String incomingValue,
}) {
  /// Converts the contradiction to the MCP/tool JSON shape.
  Map<String, Object?> toJson() => {'incoming_value': incomingValue, 'existing': existing.toJson()};
}
