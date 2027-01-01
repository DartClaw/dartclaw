import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:postgres/postgres.dart' as pg;

import 'postgres_connection_posture.dart';
import 'postgres_dispatch_policy.dart';
import 'postgres_schema_gate.dart';
import 'sql_placeholder_rewriter.dart';

part 'postgres_interlock.dart';

/// A session read inside publication must share the fact's transaction for the final evidence check.
Future<T> withStorageTransaction<T>(DatabaseBackend backend, Future<T> Function(DatabaseBackend) body) {
  if (backend case PostgresBackend(_matchingTransaction: final tx?)) return body(tx);
  return backend.transaction(body);
}

/// PostgreSQL implementation of the portable database contract.
final class PostgresBackend implements DatabaseBackend {
  new _(this._pool, this.connectionPosture, this._auditLogger, this.writer, this.installation)
    : databaseIdentity = connectionPosture.databaseIdentity,
      _recoverySchemaValidationForTesting = null,
      _policy = PostgresDispatchPolicy(connectionPosture.databaseIdentity);

  /// Creates a backend around a recording pool for pre-dispatch tests.
  @visibleForTesting
  new forTesting({
    pg.Pool<void>? pool,
    this.writer,
    required this.connectionPosture,
    Future<void> Function(PostgresBackend backend)? recoverySchemaValidationForTesting,
  }) : installation = null,
       assert(pool != null || writer != null),
       _pool = pool,
       databaseIdentity = connectionPosture.databaseIdentity,
       _auditLogger = null,
       _recoverySchemaValidationForTesting = recoverySchemaValidationForTesting,
       _policy = PostgresDispatchPolicy(connectionPosture.databaseIdentity);

  static final _log = Logger('PostgresBackend');
  final pg.Pool<void>? _pool;

  /// The isolated installation's dedicated owner, when opened under the interlock.
  final PostgresInterlock? writer;

  /// Matching protected root validated on first open and on every replacement session.
  final PostgresInstallation? installation;
  final Object _transactionZoneKey = Object();
  final PostgresDispatchPolicy _policy;
  final GuardAuditLogger? _auditLogger;
  GuardAuditLogger? _activeAudit;
  final Future<void> Function(PostgresBackend backend)? _recoverySchemaValidationForTesting;

  /// Checked settings retained for the dedicated serving interlock session.
  final PostgresConnectionPosture connectionPosture;

  /// Safe host, port, and database label.
  final String databaseIdentity;

  bool _closed = false;

  /// Acquires [writer] for exclusive owner-session SQL over [installation], or opens a bounded pool.
  ///
  /// The pool serves setup and inspection. It neither prepares nor validates a schema.
  static Future<PostgresBackend> open({
    required String dsn,
    required int poolSize,
    String credentialRef = 'database.url',
    String? namespace,
    GuardAuditLogger? auditLogger,
    PostgresInterlock? writer,
    PostgresInstallation? installation,
    bool initialize = false,
    void Function(StorageException)? onFatalLoss,
  }) async {
    if (poolSize <= 0) {
      throw StorageConnectionException(operation: 'connect', guidance: 'Provide a positive PostgreSQL pool size.');
    }
    if ((installation == null) != (writer == null)) {
      throw ArgumentError('An installation and its writer open together');
    }
    final posture = evaluatePostgresConnectionPosture(dsn, credentialRef: credentialRef, namespace: namespace);
    final policy = PostgresDispatchPolicy(posture.databaseIdentity);
    final pool = writer == null
        ? pg.Pool<void>.withEndpoints(
            [posture.endpoint],
            settings: pg.PoolSettings(
              maxConnectionCount: poolSize,
              connectTimeout: policy.poolWaitCeiling,
              onOpen: namespace == null
                  ? null
                  : (connection) =>
                        connection.execute('SET search_path TO "$namespace"', queryMode: pg.QueryMode.simple),
              sslMode: posture.sslMode,
            ),
          )
        : null;
    final backend = PostgresBackend._(pool, posture, auditLogger, writer, installation);
    var opened = false;
    try {
      if (writer != null) {
        if (onFatalLoss == null) throw ArgumentError.notNull('onFatalLoss');
        await writer.acquire(backend: backend, onFatalLoss: onFatalLoss, initialize: initialize);
      } else {
        await backend._initialize(initialize);
      }
      opened = true;
      return backend;
    } on pg.ServerException catch (error) {
      if (!_isAuthenticationFailure(error.code)) rethrow;
      await _writeAudit(auditLogger, posture, verdict: 'deny', decision: 'auth_failure');
      throw StorageConnectionException(
        operation: 'authenticate',
        databaseIdentity: posture.databaseIdentity,
        guidance: 'Check the configured PostgreSQL credential reference and role access.',
      );
    } on StorageQueryException catch (error) {
      if (!_isAuthenticationFailure(error.sqlState)) rethrow;
      await _writeAudit(auditLogger, posture, verdict: 'deny', decision: 'auth_failure');
      throw StorageConnectionException(
        operation: 'authenticate',
        databaseIdentity: posture.databaseIdentity,
        guidance: 'Check the configured PostgreSQL credential reference and role access.',
      );
    } finally {
      if (!opened) {
        if (writer != null && writer._backend == backend) await writer.release();
        await pool?.close(force: true);
        await _writeAudit(backend._activeAudit, posture, verdict: 'allow', decision: 'close');
      }
    }
  }

  Future<void> _initialize(bool initialize) async {
    final probe = await _policy.run<pg.Result>(
      'server version',
      (markDispatched) {
        return _lease((connection) async {
          markDispatched();
          return _driverExecute(
            connection,
            'SELECT current_setting(\'server_version_num\')::integer AS version, '
            'rolsuper FROM pg_roles WHERE rolname = current_user',
          );
        });
      },
      timeoutMeansPoolExhausted: false,
      passThrough: (error) => error is pg.ServerException,
    );
    final row = probe.single.toColumnMap();
    final version = row['version'] as int;
    if (version < 140000) {
      throw StorageConnectionException(
        operation: 'server version',
        databaseIdentity: databaseIdentity,
        guidance: 'PostgreSQL 14 or newer is required.',
      );
    }
    if (row['rolsuper'] == true) {
      _log.warning(
        'The PostgreSQL runtime role is a superuser. Use an administrator role for provisioning and one '
        'least-privilege runtime role for DartClaw.',
      );
    }
    if (_auditLogger case final logger?) await _auditOpen(logger);
    if (installation case final installation?) {
      await PostgresSchemaGate.prepare(
        this,
        databaseIdentity: databaseIdentity,
        installation: installation,
        initialize: initialize,
      );
      // The installed CLI may write into the instance root only after both stores match.
      if (_auditLogger == null && !initialize) {
        await _auditOpen(GuardAuditLogger(dataDir: installation.marker.parent.path));
      }
    }
  }

  Future<void> _auditOpen(GuardAuditLogger logger) async {
    await _writeAudit(logger, connectionPosture, verdict: 'allow', decision: 'open');
    _activeAudit = logger;
  }

  @override
  Future<int> execute(String sql, [List<Object?> parameters = const []]) async {
    final result = await _run('execute', sql, parameters);
    return result.affectedRows;
  }

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> parameters = const []]) async {
    final result = await _run('query', sql, parameters);
    return _rows(result);
  }

  @override
  Future<DatabaseStatement> prepare(String sql) async {
    _ensureOpen();
    final transaction = _matchingTransaction;
    if (transaction != null) return transaction._prepare(sql);
    return _PostgresOwnerStatement(this, sql, writer?._capture());
  }

  @override
  Future<T> transaction<T>(Future<T> Function(DatabaseBackend tx) body) async {
    _ensureOpen();
    if (_matchingTransaction != null) throw const NestedTransactionError();
    try {
      return await _dispatch<T>('transaction', (markDispatched) {
        return _lease((connection) async {
          _ensureOpen();
          markDispatched();
          await _driverExecute(connection, 'BEGIN', queryMode: pg.QueryMode.simple);
          _checkSession(connection);
          final transaction = _PostgresTransaction(this, connection);
          late T value;
          try {
            value = await runZoned(() => body(transaction), zoneValues: {_transactionZoneKey: transaction});
          } catch (error, stackTrace) {
            try {
              _checkSession(connection);
              await _driverExecute(connection, 'ROLLBACK', queryMode: pg.QueryMode.simple);
            } catch (_) {}
            await transaction._deactivate();
            if (error is StorageException) rethrow;
            throw _PostgresBodyFailure(error, stackTrace);
          }
          try {
            _checkSession(connection);
            await _driverExecute(connection, 'COMMIT', queryMode: pg.QueryMode.simple);
            return value;
          } finally {
            await transaction._deactivate();
          }
        });
      }, passThrough: (error) => error is _PostgresBodyFailure);
    } on _PostgresBodyFailure catch (failure) {
      Error.throwWithStackTrace(failure.error, failure.stackTrace);
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    if (_matchingTransaction != null) {
      throw StateError('Cannot close a backend from its active transaction');
    }
    await writer?.release();
    _closed = true;
    await _pool?.close();
    await _writeAudit(_activeAudit, connectionPosture, verdict: 'allow', decision: 'close');
  }

  Future<T> _lease<T>(Future<T> Function(pg.Connection connection) action) {
    final interlock = writer;
    if (interlock == null) return _withBoundedLease(_pool!, _policy.poolWaitCeiling, action);
    final admitted = interlock._capture();
    return admitted.lane.run(_policy.poolWaitCeiling, () {
      _ensureOpen();
      interlock._check(admitted);
      return action(admitted.lane.driver);
    });
  }

  Future<T> _dispatch<T>(String operation, PostgresDispatchAttempt<T> attempt, {bool Function(Object)? passThrough}) {
    Future<T> send() => _policy.run(operation, attempt, passThrough: passThrough);
    return writer?._bind(send) ?? send();
  }

  void _checkSession(pg.Connection connection) {
    final interlock = writer;
    if (interlock != null && (!identical(interlock._lane?.driver, connection) || !connection.isOpen)) {
      throw PostgresStorageMessages.recoveryPending(databaseIdentity);
    }
  }

  Future<void> _validateRecoverySchema() {
    final testingValidation = _recoverySchemaValidationForTesting;
    if (testingValidation != null) return testingValidation(this);
    return PostgresSchemaGate.validateCurrent(this, databaseIdentity: databaseIdentity, installation: installation!);
  }

  Future<pg.Result> _run(String operation, String sql, List<Object?> parameters) {
    _ensureOpen();
    final transaction = _matchingTransaction;
    if (transaction != null) {
      return transaction._run(operation, _portableSql(sql), parameters);
    }
    final query = _portableSql(sql);
    return _dispatch<pg.Result>(operation, (markDispatched) {
      return _lease((connection) async {
        _ensureOpen();
        markDispatched();
        return _driverExecute(connection, query, parameters: parameters);
      });
    });
  }

  _PostgresTransaction? get _matchingTransaction {
    final transaction = Zone.current[_transactionZoneKey];
    if (transaction is! _PostgresTransaction || !identical(transaction._owner, this)) return null;
    if (writer != null) transaction._ensureActive();
    return transaction._active ? transaction : null;
  }

  void _ensureOpen() {
    if (_closed) throw StateError('Database backend is closed');
    if (Zone.current[_transactionZoneKey] == null) writer?._capture();
  }
}

bool _isAuthenticationFailure(String? sqlState) => sqlState?.startsWith('28') ?? false;

Future<void> _writeAudit(
  GuardAuditLogger? logger,
  PostgresConnectionPosture posture, {
  required String verdict,
  required String decision,
}) async {
  await logger?.writeEntry(
    AuditEntry(
      timestamp: DateTime.now(),
      guard: 'DatabaseEgress',
      hook: 'connection',
      verdict: verdict,
      server: posture.databaseIdentity,
      decision: decision,
      credentialRef: posture.credentialRef,
    ),
  );
}

final class _PostgresTransaction implements DatabaseBackend {
  new(this._owner, this._connection);

  final PostgresBackend _owner;
  final pg.Connection _connection;
  final List<_PostgresTransactionStatement> _statements = [];
  bool _active = true;

  @override
  Future<int> execute(String sql, [List<Object?> parameters = const []]) async =>
      (await _run('execute', _portableSql(sql), parameters)).affectedRows;

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> parameters = const []]) async =>
      _rows(await _run('query', _portableSql(sql), parameters));

  @override
  Future<DatabaseStatement> prepare(String sql) => _prepare(sql);

  @override
  Future<T> transaction<T>(Future<T> Function(DatabaseBackend tx) body) {
    _ensureActive();
    return Future<T>.error(const NestedTransactionError());
  }

  @override
  Future<void> close() => Future<void>.error(StateError('Transaction handles cannot be closed'));

  Future<pg.Result> _run(String operation, pg.Sql sql, List<Object?> parameters) async {
    _ensureActive();
    try {
      return await _driverExecute(_connection, sql, parameters: parameters);
    } on PostgresServerFailure catch (error) {
      throw StorageQueryException(
        operation: operation,
        databaseIdentity: _owner.databaseIdentity,
        sqlState: error.sqlState,
        guidance: 'Correct the request before retrying.',
      );
    } on StorageException {
      rethrow;
    } on Object {
      throw StorageUnknownOutcomeException(
        operation: operation,
        databaseIdentity: _owner.databaseIdentity,
        guidance: 'Verify database state before retrying this operation.',
      );
    }
  }

  Future<_PostgresTransactionStatement> _prepare(String sql) async {
    _ensureActive();
    try {
      final statement = await _connection.prepare(_portableSql(sql));
      final wrapped = _PostgresTransactionStatement(this, statement);
      _statements.add(wrapped);
      return wrapped;
    } on pg.ServerException catch (error) {
      throw StorageQueryException(
        operation: 'prepare',
        databaseIdentity: _owner.databaseIdentity,
        sqlState: error.code,
        guidance: 'Correct the request before retrying.',
      );
    } on Object {
      throw StorageUnknownOutcomeException(
        operation: 'prepare',
        databaseIdentity: _owner.databaseIdentity,
        guidance: 'Verify database state before retrying this operation.',
      );
    }
  }

  void _ensureActive() {
    _owner._checkSession(_connection);
    if (!_active) throw StateError('Transaction is no longer active');
    _owner._ensureOpen();
  }

  Future<void> _deactivate() async {
    _active = false;
    for (final statement in _statements) {
      try {
        await statement._closeDirect();
      } on Object {
        PostgresBackend._log.warning('PostgreSQL transaction statement cleanup failed');
      }
    }
  }
}

final class _PostgresOwnerStatement implements DatabaseStatement {
  new(this._owner, this._sql, this._admission);

  final _Admission? _admission;

  final PostgresBackend _owner;
  final String _sql;
  bool _closed = false;

  @override
  Future<int> execute([List<Object?> parameters = const []]) async {
    _ensureUsable();
    return (await _owner._run('execute prepared statement', _sql, parameters)).affectedRows;
  }

  @override
  Future<List<Map<String, Object?>>> query([List<Object?> parameters = const []]) async {
    _ensureUsable();
    return _rows(await _owner._run('query prepared statement', _sql, parameters));
  }

  @override
  Future<void> close() async => _closed = true;

  void _ensureUsable() {
    if (_closed) throw StateError('Database statement is closed');
    _owner._ensureOpen();
    if (_admission case final captured?) _owner.writer!._check(captured);
  }
}

final class _PostgresTransactionStatement implements DatabaseStatement {
  new(this._transaction, this._statement);

  final _PostgresTransaction _transaction;
  final pg.Statement _statement;
  bool _closed = false;

  @override
  Future<int> execute([List<Object?> parameters = const []]) async => (await _run(parameters)).affectedRows;

  @override
  Future<List<Map<String, Object?>>> query([List<Object?> parameters = const []]) async =>
      _rows(await _run(parameters));

  Future<pg.Result> _run(List<Object?> parameters) async {
    _ensureUsable();
    try {
      return await _statement.run(parameters);
    } on pg.ServerException catch (error) {
      throw StorageQueryException(
        operation: 'prepared statement',
        databaseIdentity: _transaction._owner.databaseIdentity,
        sqlState: error.code,
        guidance: 'Correct the request before retrying.',
      );
    } on Object {
      throw StorageUnknownOutcomeException(
        operation: 'prepared statement',
        databaseIdentity: _transaction._owner.databaseIdentity,
        guidance: 'Verify database state before retrying this operation.',
      );
    }
  }

  @override
  Future<void> close() => _closeDirect();

  Future<void> _closeDirect() async {
    if (_closed) return;
    _closed = true;
    await _statement.dispose();
  }

  void _ensureUsable() {
    if (_closed) throw StateError('Database statement is closed');
    _transaction._ensureActive();
  }
}

pg.Sql _portableSql(String sql) => pg.Sql(rewriteSqlPlaceholders(sql, (ordinal) => '\$$ordinal'));

Future<pg.Result> _driverExecute(
  pg.Session session,
  Object query, {
  List<Object?> parameters = const [],
  pg.QueryMode? queryMode,
}) async {
  try {
    return await session.execute(
      query,
      parameters: [for (final value in parameters) pg.TypedValue(pg.Type.unspecified, value)],
      queryMode: queryMode,
    );
  } on pg.ServerException catch (error) {
    throw PostgresServerFailure(error.code);
  }
}

List<Map<String, Object?>> _rows(pg.Result result) => result
    .map((row) => row.toColumnMap().map((key, value) => MapEntry(key, _canonicalScalar(value))))
    .toList(growable: false);

Object? _canonicalScalar(Object? value) => switch (value) {
  null || int() || double() || String() || Uint8List() => value,
  bool() => value ? 1 : 0,
  DateTime() => value.toUtc().toIso8601String(),
  _ => throw StateError('PostgreSQL returned an unsupported scalar type'),
};

Future<T> _withBoundedLease<T>(
  pg.Pool<void> pool,
  Duration ceiling,
  Future<T> Function(pg.Connection connection) operation,
) async {
  final acquired = Completer<void>();
  var expired = false;
  final lease = pool.withConnection((connection) {
    if (expired) throw const _ExpiredLease();
    acquired.complete();
    return operation(connection);
  });
  unawaited(
    lease.then<void>(
      (_) {
        if (!acquired.isCompleted) acquired.complete();
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!acquired.isCompleted) acquired.completeError(error, stackTrace);
      },
    ),
  );
  try {
    await acquired.future.timeout(ceiling);
  } on TimeoutException {
    expired = true;
    lease.ignore();
    rethrow;
  }
  return lease;
}

final class _ExpiredLease implements Exception {
  const new();
}

final class _PostgresBodyFailure implements Exception {
  const new(this.error, this.stackTrace);

  final Object error;
  final StackTrace stackTrace;
}
