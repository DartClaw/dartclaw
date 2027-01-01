import 'dart:convert';
import 'dart:math' as math;

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'in_memory_full_text_index.dart';

/// Records portable database operations while delegating their behavior.
final class RecordingDatabaseBackend implements DatabaseBackend {
  new(DatabaseBackend delegate, {this.onRows}) : _delegate = delegate, _counts = _DatabaseOperationCounts();

  new _(this._delegate, this._counts, this.onRows);

  final DatabaseBackend _delegate;
  final _DatabaseOperationCounts _counts;

  int get executeCount => _counts.execute;
  int get prepareCount => _counts.prepare;
  int get queryCount => _counts.query;
  int get transactionCount => _counts.transaction;

  /// Observes results at the caller boundary without retaining statement payloads.
  final void Function(List<Map<String, Object?>> rows)? onRows;
  void reset() => _counts.reset();

  @override
  Future<void> close() => _delegate.close();

  @override
  Future<int> execute(String sql, [List<Object?> parameters = const []]) {
    _counts.execute++;
    return _delegate.execute(sql, parameters);
  }

  @override
  Future<DatabaseStatement> prepare(String sql) {
    _counts.prepare++;
    return _delegate.prepare(sql);
  }

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> parameters = const []]) {
    _counts.query++;
    return _delegate.query(sql, parameters).then((rows) {
      onRows?.call(rows);
      return rows;
    });
  }

  @override
  Future<T> transaction<T>(Future<T> Function(DatabaseBackend tx) body) {
    _counts.transaction++;
    return _delegate.transaction((tx) => body(RecordingDatabaseBackend._(tx, _counts, onRows)));
  }
}

final class _DatabaseOperationCounts {
  var execute = 0;
  var prepare = 0;
  var query = 0;
  var transaction = 0;

  void reset() {
    execute = 0;
    prepare = 0;
    query = 0;
    transaction = 0;
  }
}

/// Injects a failure into transaction-bound vector mutations.
final class FailingVectorMutationBackend implements DatabaseBackend {
  new(this._delegate, {required this.failAt});

  final DatabaseBackend _delegate;
  final int failAt;
  var _operation = 0;
  var mutationOutsideTransaction = false;

  @override
  Future<void> close() => _delegate.close();

  @override
  Future<int> execute(String sql, [List<Object?> parameters = const []]) {
    mutationOutsideTransaction = true;
    return Future<int>.error(StateError('vector mutation executed outside a transaction'));
  }

  @override
  Future<DatabaseStatement> prepare(String sql) {
    mutationOutsideTransaction = true;
    return Future<DatabaseStatement>.error(StateError('vector mutation prepared outside a transaction'));
  }

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> parameters = const []]) =>
      _delegate.query(sql, parameters);

  @override
  Future<T> transaction<T>(Future<T> Function(DatabaseBackend tx) body) {
    _operation = 0;
    return _delegate.transaction((tx) => body(_FailingVectorTransaction(tx, this)));
  }

  void _fail() {
    _operation++;
    if (_operation == failAt) throw StateError('injected vector mutation failure');
  }
}

final class _FailingVectorTransaction implements DatabaseBackend {
  const new(this._delegate, this._owner);

  final DatabaseBackend _delegate;
  final FailingVectorMutationBackend _owner;

  @override
  Future<void> close() => _delegate.close();

  @override
  Future<int> execute(String sql, [List<Object?> parameters = const []]) {
    _owner._fail();
    return _delegate.execute(sql, parameters);
  }

  @override
  Future<DatabaseStatement> prepare(String sql) async => _FailingVectorStatement(await _delegate.prepare(sql), _owner);

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> parameters = const []]) =>
      _delegate.query(sql, parameters);

  @override
  Future<T> transaction<T>(Future<T> Function(DatabaseBackend tx) body) => _delegate.transaction(body);
}

final class _FailingVectorStatement implements DatabaseStatement {
  const new(this._delegate, this._owner);

  final DatabaseStatement _delegate;
  final FailingVectorMutationBackend _owner;

  @override
  Future<void> close() => _delegate.close();

  @override
  Future<int> execute([List<Object?> parameters = const []]) {
    _owner._fail();
    return _delegate.execute(parameters);
  }

  @override
  Future<List<Map<String, Object?>>> query([List<Object?> parameters = const []]) => _delegate.query(parameters);
}

/// In-memory PostgreSQL vector backend double with a deliberately small SQL contract.
final class PostgresVectorTestBackend implements DatabaseBackend {
  new({this.lexicalIndexes = const {}});

  /// Text chunks the missing-vector count joins by identity, not content. Read at query time, so a test can fill it later.
  final Map<PostgresFtsTable, InMemoryFullTextIndex> lexicalIndexes;
  Map<String, _VectorRow> _rows = {};
  final List<({String sql, List<Object?> parameters})> queries = [];
  final List<String> prepared = [];
  List<Map<String, Object?>>? listResultOverride;
  List<Map<String, Object?>>? searchResultOverride;
  var transactions = 0;
  var failNextInsert = false;
  var _closed = false;

  @override
  Future<void> close() async => _closed = true;

  @override
  Future<int> execute(String sql, [List<Object?> parameters = const []]) async {
    _ensureOpen();
    final table = _table(sql);
    if (!RegExp('^DELETE FROM $table WHERE user_id = \\?', caseSensitive: false).hasMatch(sql.trimLeft())) {
      throw StateError('Unexpected vector delete SQL: $sql');
    }
    if (parameters.isEmpty || parameters.first is! String || parameters.length > 2) {
      throw StateError('Unexpected vector delete parameters: $parameters');
    }
    final owner = parameters.first as String;
    final before = _rows.length;
    if (parameters.length == 1) {
      _rows.removeWhere((_, row) => row.table == table && row.userId == owner);
    } else {
      final selected = {
        for (final identity in (jsonDecode(parameters[1] as String) as List).cast<Map<String, Object?>>())
          _key(table, owner, identity['document_id'] as String, identity['chunk_index'] as int),
      };
      _rows.removeWhere((key, _) => selected.contains(key));
    }
    return before - _rows.length;
  }

  @override
  Future<DatabaseStatement> prepare(String sql) async {
    _ensureOpen();
    final table = _table(sql);
    _requireSql(
      sql,
      RegExp(
        'INSERT INTO $table\\s*\\(user_id, document_id, chunk_index, content_hash, model_fingerprint, dimension, embedding\\)'
        r'\s*SELECT \?, \?, \?, \?, \?, \?, CAST\(\? AS public\.vector\)\s*FROM \w+ chunk WHERE .* FOR SHARE$',
        caseSensitive: false,
        dotAll: true,
      ),
      'vector insert',
    );
    prepared.add(sql);
    return _PostgresVectorInsertStatement(this, sql);
  }

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> parameters = const []]) async {
    _ensureOpen();
    queries.add((sql: sql, parameters: List.unmodifiable(parameters)));
    final table = _table(sql);
    if (sql.contains('SELECT COUNT(*)')) return _missingCount(table, sql, parameters);
    if (sql.contains('WITH query_vector')) {
      _validateSearchSql(sql, parameters);
      final override = searchResultOverride;
      if (override != null) return override;
      final query = _parseVector(parameters[0] as String);
      final owner = parameters[1] as String;
      final fingerprint = parameters[2] as String;
      final dimension = parameters[3] as int;
      final limit = parameters.last as int;
      final scope = parameters.length > 6 ? (jsonDecode(parameters[5] as String) as List).cast<String>().toSet() : null;
      final matches = _rows.values
          .where(
            (row) =>
                row.table == table &&
                row.userId == owner &&
                row.fingerprint == fingerprint &&
                row.dimension == dimension &&
                row.vector.length == dimension &&
                _norm(row.vector) > 0 &&
                (scope == null ||
                    scope.contains(
                      sql.contains('chunk.session_id')
                          ? row.documentId.substring(0, row.documentId.lastIndexOf('/'))
                          : row.documentId,
                    )),
          )
          .map(
            (row) => <String, Object?>{
              'document_id': row.documentId,
              'chunk_index': row.chunkIndex,
              'content_hash': row.contentHash,
              'score': _dot(query, row.vector) / (_norm(query) * _norm(row.vector)),
            },
          )
          .toList();
      matches.sort((left, right) {
        final scoreOrder = (right['score'] as double).compareTo(left['score'] as double);
        if (scoreOrder != 0) return scoreOrder;
        final documentOrder = (left['document_id'] as String).compareTo(right['document_id'] as String);
        return documentOrder != 0 ? documentOrder : (left['chunk_index'] as int).compareTo(right['chunk_index'] as int);
      });
      return matches.take(limit).toList(growable: false);
    }
    final documentIds = _validateListSql(sql, parameters);
    final override = listResultOverride;
    if (override != null) return override;
    final owner = parameters.first as String;
    final selected =
        _rows.values
            .where(
              (row) =>
                  row.table == table &&
                  row.userId == owner &&
                  (documentIds == null || documentIds.contains(row.documentId)),
            )
            .toList()
          ..sort((left, right) {
            final documentOrder = left.documentId.compareTo(right.documentId);
            return documentOrder != 0 ? documentOrder : left.chunkIndex.compareTo(right.chunkIndex);
          });
    return [
      for (final row in selected)
        {
          'document_id': row.documentId,
          'chunk_index': row.chunkIndex,
          'content_hash': row.contentHash,
          'model_fingerprint': row.fingerprint,
          'dimension': row.dimension,
          'embedding': '[${row.vector.join(',')}]',
        },
    ];
  }

  @override
  Future<T> transaction<T>(Future<T> Function(DatabaseBackend tx) body) async {
    _ensureOpen();
    transactions++;
    final before = Map<String, _VectorRow>.from(_rows);
    try {
      return await body(this);
    } catch (_) {
      _rows = before;
      rethrow;
    }
  }

  Future<List<Map<String, Object?>>> _missingCount(String table, String sql, List<Object?> parameters) async {
    if (parameters case [final String owner, final String fingerprint]) {
      final chunks = lexicalIndexes.entries.singleWhere(
        (entry) => sql.contains('FROM ${entry.key.baseTable} AS chunk'),
      );
      final stored = {
        for (final row in _rows.values)
          if (row.table == table && row.userId == owner && row.fingerprint == fingerprint)
            (row.documentId, row.chunkIndex),
      };
      final current = await chunks.value.listRecent(userId: owner, limit: 1 << 30);
      final count = current.where((chunk) => !stored.contains((chunk.id, chunk.chunkIndex))).length;
      return [
        {'count': count},
      ];
    }
    throw StateError('Unexpected vector count parameters: $parameters');
  }

  void _insert(String sql, List<Object?> parameters) {
    if (failNextInsert) {
      failNextInsert = false;
      throw StateError('injected insert failure');
    }
    if (parameters.length != 11 ||
        parameters[0] is! String ||
        parameters[1] is! String ||
        parameters[2] is! int ||
        parameters[3] is! String ||
        parameters[4] is! String ||
        parameters[5] is! int ||
        parameters[6] is! String ||
        // The guard binds the owner, document, chunk and content hash of the row being published.
        jsonEncode(parameters.sublist(7)) != jsonEncode(parameters.sublist(0, 4))) {
      throw StateError('Unexpected vector insert parameters: $parameters');
    }
    final table = _table(sql);
    final vector = _parseVector(parameters[6] as String);
    final dimension = parameters[5] as int;
    if (dimension != vector.length) throw StateError('Vector insert dimension does not match its literal');
    final row = _VectorRow(
      table: table,
      userId: parameters[0] as String,
      documentId: parameters[1] as String,
      chunkIndex: parameters[2] as int,
      contentHash: parameters[3] as String,
      fingerprint: parameters[4] as String,
      dimension: dimension,
      vector: vector,
    );
    _rows[_key(table, row.userId, row.documentId, row.chunkIndex)] = row;
  }

  void _validateSearchSql(String sql, List<Object?> parameters) {
    _requireSql(
      sql,
      RegExp(
        r'WHERE\s+user_id = \?\s+AND model_fingerprint = \?\s+AND dimension = \?'
        r'\s+AND public\.vector_dims\(embedding\) = \?\s+AND public\.vector_norm\(embedding\) > 0',
        caseSensitive: false,
      ),
      'vector search predicates',
    );
    _requireSql(
      sql,
      RegExp(r'ORDER BY\s+score DESC,\s*document_id,\s*chunk_index\s+LIMIT \?', caseSensitive: false),
      'vector search order',
    );
    if (parameters.length < 6 ||
        parameters[0] is! String ||
        parameters[1] is! String ||
        parameters[2] is! String ||
        parameters[3] is! int ||
        parameters[4] is! int ||
        parameters.last is! int) {
      throw StateError('Unexpected vector search parameters: $parameters');
    }
    final vector = _parseVector(parameters[0] as String);
    final dimension = parameters[3] as int;
    if (dimension != vector.length || parameters[4] != dimension || (parameters.last as int) <= 0) {
      throw StateError('Vector search parameters are bound in the wrong order: $parameters');
    }
  }

  Set<String>? _validateListSql(String sql, List<Object?> parameters) {
    final scoped = parameters.length == 2;
    final scope = scoped ? r'AND document_id IN \(SELECT jsonb_array_elements_text\(\?::jsonb\)\)\s+' : '';
    _requireSql(
      sql,
      RegExp(r'WHERE\s+user_id = \?\s+' + scope + r'ORDER BY\s+document_id,\s*chunk_index', caseSensitive: false),
      'vector list',
    );
    if (parameters.isEmpty || parameters.length > 2 || parameters.any((value) => value is! String)) {
      throw StateError('Unexpected vector list parameters: $parameters');
    }
    return scoped ? (jsonDecode(parameters.last as String) as List).cast<String>().toSet() : null;
  }

  void _ensureOpen() {
    if (_closed) throw StateError('closed');
  }

  static String _table(String sql) {
    final matches = SchemaIdentity.vectors.tables
        .map((table) => table.name)
        .where((table) => RegExp('\\b$table\\b').hasMatch(sql))
        .toList();
    if (matches.length != 1) throw StateError('SQL must name exactly one vector table: $sql');
    return matches.single;
  }

  static String _key(String table, String owner, String documentId, int chunkIndex) =>
      '$table\u0000$owner\u0000$documentId\u0000$chunkIndex';
}

final class _PostgresVectorInsertStatement implements DatabaseStatement {
  new(this._backend, this._sql);

  final PostgresVectorTestBackend _backend;
  final String _sql;
  var _closed = false;

  @override
  Future<void> close() async => _closed = true;

  @override
  Future<int> execute([List<Object?> parameters = const []]) async {
    if (_closed) throw StateError('closed statement');
    _backend._insert(_sql, parameters);
    return 1;
  }

  @override
  Future<List<Map<String, Object?>>> query([List<Object?> parameters = const []]) =>
      throw StateError('vector insert statements do not return rows');
}

final class _VectorRow {
  const new({
    required this.table,
    required this.userId,
    required this.documentId,
    required this.chunkIndex,
    required this.contentHash,
    required this.fingerprint,
    required this.dimension,
    required this.vector,
  });

  final String table;
  final String userId;
  final String documentId;
  final int chunkIndex;
  final String contentHash;
  final String fingerprint;
  final int dimension;
  final List<double> vector;
}

/// An empty PostgreSQL namespace that answers the vector capability checks.
final class PostgresVectorSchemaTestBackend implements DatabaseBackend {
  new({
    this.extensionAvailable = true,
    this.typeAvailable = true,
    this.failCapability = false,
    this.programmingFailure = false,
  });

  final bool extensionAvailable;
  final bool typeAvailable;
  final bool failCapability;
  final bool programmingFailure;
  final List<({String sql, List<Object?> parameters})> queries = [];
  final List<String> executed = [];
  var transactions = 0;

  @override
  Future<void> close() async {}

  @override
  Future<int> execute(String sql, [List<Object?> parameters = const []]) async {
    executed.add(sql);
    return 1;
  }

  @override
  Future<DatabaseStatement> prepare(String sql) => throw StateError('prepare is not expected');

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> parameters = const []]) async {
    queries.add((sql: sql, parameters: List.unmodifiable(parameters)));
    if (sql.contains('FROM pg_catalog.pg_extension')) {
      return [
        {'extension_available': extensionAvailable ? 1 : 0, 'type_available': typeAvailable ? 1 : 0},
      ];
    }
    if (sql.contains('CAST(CAST')) {
      if (programmingFailure) throw StateError('programming sentinel');
      if (failCapability) {
        throw StorageQueryException(operation: 'query', guidance: 'driver-secret');
      }
      return [
        {'cast_value': '[1,0]', 'dimensions': 2, 'distance': 0.0, 'norm': 1.0},
      ];
    }
    if (sql.contains('FROM information_schema.tables') || sql.contains('FROM pg_class')) return const [];
    throw StateError('Unexpected query: $sql');
  }

  @override
  Future<T> transaction<T>(Future<T> Function(DatabaseBackend tx) body) {
    transactions++;
    return body(this);
  }
}

void _requireSql(String sql, RegExp expected, String operation) {
  if (!expected.hasMatch(sql)) throw StateError('Unexpected $operation SQL: $sql');
}

List<double> _parseVector(String value) {
  if (!value.startsWith('[') || !value.endsWith(']')) throw StateError('Unexpected vector literal: $value');
  return value.substring(1, value.length - 1).split(',').map(double.parse).toList(growable: false);
}

double _dot(List<double> left, List<double> right) {
  var value = 0.0;
  for (var index = 0; index < left.length; index++) {
    value += left[index] * right[index];
  }
  return value;
}

double _norm(List<double> vector) => math.sqrt(_dot(vector, vector));
