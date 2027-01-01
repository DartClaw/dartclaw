import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import '../storage/schema_identity.dart';
import 'postgres_fts_index.dart';

/// Selects one fixed vector corpus prepared by the storage schema gate.
final class VectorTable {
  /// Memory-chunk vector projection.
  static final memoryChunks = VectorTable._('memory_vectors', PostgresFtsTable.memoryChunks);

  /// Conversation-chunk vector projection.
  static final conversationChunks = VectorTable._('conversation_vectors', PostgresFtsTable.conversationChunks);

  /// Evidence-chunk vector projection, with labels stored on its lexical chunks.
  static final evidenceChunks = VectorTable._('evidence_vectors', PostgresFtsTable.evidenceChunks);

  const new _(this.tableName, this.chunks);

  /// Fixed database table name selected by this descriptor.
  final String tableName;

  /// Lexical table that authenticates candidate visibility.
  final PostgresFtsTable chunks;
}

/// PostgreSQL pgvector implementation of [VectorIndex].
final class PostgresVectorIndex implements VectorIndex {
  /// Creates an index over one fixed vector corpus.
  new(DatabaseBackend backend, {required VectorTable table}) : _backend = backend, _table = table;

  final DatabaseBackend _backend;
  final VectorTable _table;

  String get _digest => "encode(sha256(convert_to(chunk.${_table.chunks.textColumn},'UTF8')),'hex')";

  @override
  Future<List<VectorMatch>> search(
    List<double> queryVector, {
    required String userId,
    required String modelFingerprint,
    int limit = 20,
    DomainLabels? anyLabelOf,
    FullTextSearchScope? scope,
  }) async {
    final filter = _table.chunks.scopeClause(scope, anyLabelOf, prefix: 'chunk.');
    if (filter == null) return const [];
    // A superseded chunk cannot consume even the last candidate slot while its postcommit replacement is pending.
    final currentChunk = _linkedChunk(
      _table.tableName,
      '${filter.clause} AND $_digest = ${_table.tableName}.content_hash',
    );
    final query = _validatedQuery(queryVector, modelFingerprint: modelFingerprint, limit: limit);
    if (_norm(query) == 0) return const [];
    final literal = _vectorLiteral(query);
    final rows = await _backend.query(
      '''
        WITH query_vector AS MATERIALIZED (
          SELECT CAST(? AS public.vector) AS embedding
        ), candidates AS MATERIALIZED (
          SELECT document_id, chunk_index, content_hash, embedding
          FROM ${_table.tableName}
          WHERE user_id = ? AND model_fingerprint = ? AND dimension = ?
            AND public.vector_dims(embedding) = ? AND public.vector_norm(embedding) > 0
            AND $currentChunk
        )
        SELECT document_id, chunk_index, content_hash,
               1 - (candidates.embedding OPERATOR(public.<=>) query_vector.embedding) AS score
        FROM candidates CROSS JOIN query_vector
        ORDER BY score DESC, document_id, chunk_index
        LIMIT ?
      ''',
      [literal, userId, modelFingerprint, query.length, query.length, ...filter.parameters, limit],
    );
    return List.unmodifiable(rows.map((row) => _postgresMatch(row, _table)));
  }

  @override
  Future<int> missingCount({
    required String userId,
    required String modelFingerprint,
    FullTextSearchScope? scope,
  }) async {
    final chunks = _table.chunks;
    final filter = chunks.scopeClause(scope, null, prefix: 'chunk.');
    if (filter == null) return 0;
    final rows = await _backend.query(
      '''
        SELECT COUNT(*) AS count FROM ${chunks.baseTable} AS chunk
        WHERE chunk.${chunks.userColumn} = ? ${filter.clause}
          AND NOT EXISTS (
            SELECT 1 FROM ${_table.tableName} AS vector
            WHERE vector.user_id = chunk.${chunks.userColumn}
              AND vector.document_id = chunk.${chunks.idColumn}
              AND vector.chunk_index = chunk.${chunks.chunkIndexColumn}
              AND vector.content_hash = $_digest
              AND vector.model_fingerprint = ?
          )
      ''',
      [userId, ...filter.parameters, modelFingerprint],
    );
    return rows.single['count'] as int;
  }

  /// Whether this optional projection is installed in the active schema.
  Future<bool> isInstalled() async {
    final rows = await _backend.query(
      "SELECT to_regclass(format('%I.%I', current_schema(), ?::text)) IS NOT NULL AS available",
      [_table.tableName],
    );
    return rows.single['available'] == 1;
  }

  /// Deletes vectors whose corresponding lexical chunks are absent.
  Future<void> deleteUnlinked({String? userId}) async {
    await _backend.execute(
      '''DELETE FROM ${_table.tableName} AS vector
         WHERE NOT ${_linkedChunk('vector', '')} ${userId == null ? '' : 'AND vector.user_id = ?'}''',
      [?userId],
    );
  }

  String _linkedChunk(String vector, String predicate) {
    final chunks = _table.chunks;
    return '''
    EXISTS (
      SELECT 1 FROM ${chunks.baseTable} AS chunk
      WHERE chunk.${chunks.userColumn} = $vector.user_id
        AND chunk.${chunks.idColumn} = $vector.document_id
        AND chunk.${chunks.chunkIndexColumn} = $vector.chunk_index
        $predicate
    )
  ''';
  }

  @override
  Future<List<VectorRecord>> list({required String userId, Set<String>? documentIds}) async {
    final rows = await _backend.query(
      '''
        SELECT document_id, chunk_index, content_hash, model_fingerprint, dimension,
               CAST(embedding AS text) AS embedding
        FROM ${_table.tableName}
        WHERE user_id = ?
        ${documentIds == null ? '' : 'AND document_id IN (SELECT jsonb_array_elements_text(?::jsonb))'}
        ORDER BY document_id, chunk_index
      ''',
      [userId, if (documentIds != null) jsonEncode(documentIds.toList())],
    );
    return List.unmodifiable(rows.map((row) => _postgresRecord(row, _table)));
  }

  @override
  Future<void> upsert(
    Iterable<VectorRecord> records, {
    required String userId,
    Set<VectorIdentity> retire = const {},
  }) async {
    final replacements = _storedRecords(records);
    if (replacements.isEmpty && retire.isEmpty) return;
    await _backend.transaction((tx) async {
      await _deleteIdentities(tx, _table, {...retire, ...replacements.keys}, userId);
      await _insert(tx, replacements.values, userId);
    });
  }

  @override
  Future<void> delete(Iterable<VectorIdentity> identities, {required String userId}) async {
    final selected = identities.toSet();
    if (selected.isEmpty) return;
    await _backend.transaction((tx) => _deleteIdentities(tx, _table, selected, userId));
  }

  @override
  Future<void> replaceAll(Iterable<VectorRecord> records, {required String userId}) async {
    final replacements = _storedRecords(records);
    await _backend.transaction((tx) async {
      await tx.execute('DELETE FROM ${_table.tableName} WHERE user_id = ?', [userId]);
      await _insert(tx, replacements.values, userId);
    });
  }

  Future<void> _insert(DatabaseBackend backend, Iterable<_StoredVector> records, String userId) async {
    // The content check and publication share the transaction. A replacement
    // cannot slip between a successful guard and the vector insert.
    final source = _table.chunks;
    final statement = await backend.prepare('''INSERT INTO ${_table.tableName}
         (user_id, document_id, chunk_index, content_hash, model_fingerprint, dimension, embedding)
         SELECT ?, ?, ?, ?, ?, ?, CAST(? AS public.vector)
         FROM ${source.baseTable} chunk WHERE ${source.userColumn} = ? AND ${source.idColumn} = ?
           AND ${source.chunkIndexColumn} = ? AND $_digest = ? FOR SHARE''');
    try {
      for (final stored in records) {
        final record = stored.record;
        final inserted = await statement.execute([
          userId,
          record.documentId,
          record.chunkIndex,
          record.contentHash,
          record.modelFingerprint,
          stored.values.length,
          _vectorLiteral(stored.values),
          userId,
          record.documentId,
          record.chunkIndex,
          record.contentHash,
        ]);
        if (inserted != 1) throw StateError('Chunk changed before vector publication');
      }
    } finally {
      await statement.close();
    }
  }
}

final class _StoredVector {
  const new _(this.record, this.values);

  final VectorRecord record;
  final List<double> values;
}

Map<VectorIdentity, _StoredVector> _storedRecords(Iterable<VectorRecord> records) {
  final replacements = <VectorIdentity, _StoredVector>{};
  for (final record in records) {
    final values = _float32Values(record.vector, 'record.vector');
    final identity = VectorIdentity(documentId: record.documentId, chunkIndex: record.chunkIndex);
    replacements.remove(identity);
    replacements[identity] = _StoredVector._(record, values);
  }
  return replacements;
}

Future<void> _deleteIdentities(
  DatabaseBackend backend,
  VectorTable table,
  Set<VectorIdentity> identities,
  String userId,
) async {
  final selected = _sortedIdentities(identities);
  if (selected.isEmpty) return;
  await backend.execute(
    '''DELETE FROM ${table.tableName} WHERE user_id = ? AND (document_id, chunk_index) IN (
         SELECT document_id, chunk_index FROM jsonb_to_recordset(?::jsonb) AS doomed(document_id text, chunk_index bigint)
       )''',
    [
      userId,
      jsonEncode([
        for (final identity in selected) {'document_id': identity.documentId, 'chunk_index': identity.chunkIndex},
      ]),
    ],
  );
}

List<VectorIdentity> _sortedIdentities(Iterable<VectorIdentity> identities) {
  final selected = identities.toSet().toList(growable: false);
  selected.sort((left, right) {
    final documentOrder = left.documentId.compareTo(right.documentId);
    return documentOrder != 0 ? documentOrder : left.chunkIndex.compareTo(right.chunkIndex);
  });
  return selected;
}

List<double> _validatedQuery(List<double> query, {required String modelFingerprint, required int limit}) {
  if (query.isEmpty) throw ArgumentError.value(query, 'queryVector', 'must not be empty');
  if (modelFingerprint.isEmpty) {
    throw ArgumentError.value(modelFingerprint, 'modelFingerprint', 'must not be empty');
  }
  if (limit <= 0) throw ArgumentError.value(limit, 'limit', 'must be positive');
  return _float32Values(query, 'queryVector');
}

List<double> _float32Values(List<double> values, String name) {
  final bytes = ByteData(values.length * Float32List.bytesPerElement);
  final result = List<double>.filled(values.length, 0, growable: false);
  for (var index = 0; index < values.length; index++) {
    final value = values[index];
    if (!value.isFinite) throw ArgumentError.value(value, '$name[$index]', 'must be finite');
    bytes.setFloat32(index * Float32List.bytesPerElement, value, Endian.little);
    final stored = bytes.getFloat32(index * Float32List.bytesPerElement, Endian.little);
    if (!stored.isFinite) throw ArgumentError.value(value, '$name[$index]', 'must fit finite float32');
    result[index] = stored;
  }
  return result;
}

VectorRecord _postgresRecord(Map<String, Object?> row, VectorTable table) {
  try {
    final dimension = _storedPositiveInt(row, 'dimension');
    final vector = _parseVector(_storedString(row, 'embedding'));
    if (vector.length != dimension) throw const FormatException('dimension mismatch');
    return VectorRecord(
      documentId: _storedString(row, 'document_id'),
      chunkIndex: _storedNonNegativeInt(row, 'chunk_index'),
      contentHash: _storedString(row, 'content_hash'),
      modelFingerprint: _storedString(row, 'model_fingerprint'),
      vector: vector,
    );
  } on FormatException {
    throw _corruptProjection(table, 'invalid PostgreSQL vector record');
  }
}

VectorMatch _postgresMatch(Map<String, Object?> row, VectorTable table) {
  try {
    return VectorMatch(
      documentId: _storedString(row, 'document_id'),
      chunkIndex: _storedNonNegativeInt(row, 'chunk_index'),
      contentHash: _storedString(row, 'content_hash'),
      score: _storedFiniteDouble(row, 'score'),
    );
  } on FormatException {
    throw _corruptProjection(table, 'invalid PostgreSQL vector match');
  }
}

String _storedString(Map<String, Object?> row, String name) {
  final value = row[name];
  if (value is! String || value.isEmpty) throw FormatException('invalid $name');
  return value;
}

int _storedNonNegativeInt(Map<String, Object?> row, String name) {
  final value = row[name];
  if (value is! int || value < 0) throw FormatException('invalid $name');
  return value;
}

int _storedPositiveInt(Map<String, Object?> row, String name) {
  final value = row[name];
  if (value is! int || value <= 0) throw FormatException('invalid $name');
  return value;
}

double _storedFiniteDouble(Map<String, Object?> row, String name) {
  final value = row[name];
  if (value is! num) throw FormatException('invalid $name');
  final result = value.toDouble();
  if (!result.isFinite) throw FormatException('invalid $name');
  return result;
}

List<double> _parseVector(String encoded) {
  if (!encoded.startsWith('[') || !encoded.endsWith(']')) throw const FormatException('invalid vector text');
  final body = encoded.substring(1, encoded.length - 1);
  if (body.isEmpty) throw const FormatException('empty vector text');
  final values = body.split(',').map(double.parse).toList(growable: false);
  if (values.any((value) => !value.isFinite)) throw const FormatException('non-finite vector text');
  return values;
}

String _vectorLiteral(List<double> values) => '[${values.join(',')}]';

double _norm(List<double> values) {
  var sum = 0.0;
  for (final value in values) {
    sum += value * value;
  }
  return math.sqrt(sum);
}

SchemaIncompatibleException _corruptProjection(VectorTable table, String difference) => SchemaIncompatibleException(
  storeName: table.tableName,
  foundEpoch: 'current',
  expectedEpoch: SchemaIdentity.currentEpoch,
  differences: [difference],
  action: 'Reset and rebuild only the derived vector projection.',
);
