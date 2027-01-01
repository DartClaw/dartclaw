part of 'postgres_backend.dart';

/// Opens the dedicated PostgreSQL session used by [PostgresInterlock].
typedef PostgresInterlockConnectionFactory = Future<PostgresInterlockConnection> Function(
  PostgresConnectionPosture posture,
);

/// Test hook run before recovery compatibility validation.
@visibleForTesting
typedef PostgresRecoverySchemaGate = Future<void> Function(PostgresBackend backend);

/// Test seam for the session-pinned interlock connection.
abstract interface class PostgresInterlockConnection {
  /// Exercises the production session protocol with a controllable driver.
  @visibleForTesting
  factory driver(pg.Connection connection) = _DriverInterlockConnection;

  /// Whether the driver session is still open.
  bool get isOpen;

  /// Completes when the driver session closes.
  Future<void> get closed;

  /// Attempts to acquire the configured session advisory lock.
  Future<bool> tryAcquire(int key);

  /// Whether this session still owns the configured advisory lock.
  Future<bool> owns(int key);

  /// PostgreSQL's numeric server version.
  Future<int> serverVersion();

  /// Closes the driver session.
  Future<void> close();
}

/// Redaction-safe messages shared by PostgreSQL ownership and store probes.
abstract final class PostgresStorageMessages {
  /// Refuses a second serving instance for the same database.
  static StorageConnectionException ownershipConflict(String identity) => StorageConnectionException(
    operation: 'startup interlock',
    databaseIdentity: identity,
    guidance:
        'Another DartClaw serving instance owns this PostgreSQL database. '
        'Stop the other instance or use a separate database.',
  );

  /// Refuses storage access while ownership is uncertain.
  static StorageConnectionException recoveryPending(String identity) => StorageConnectionException(
    operation: 'interlock recovery',
    databaseIdentity: identity,
    guidance: 'PostgreSQL ownership recovery is pending. Retry after this instance has reacquired and revalidated it.',
  );

  /// Reports a competing holder encountered during recovery.
  static StorageConnectionException competingHolder(String identity) => StorageConnectionException(
    operation: 'interlock recovery',
    databaseIdentity: identity,
    guidance:
        'Another DartClaw serving instance acquired this PostgreSQL database. '
        'Stop the other instance or use a separate database, then restart DartClaw.',
  );

  /// Reports that PostgreSQL could not be reached within the recovery budget.
  static StorageConnectionException recoveryBudgetExhausted(String identity) => StorageConnectionException(
    operation: 'interlock recovery',
    databaseIdentity: identity,
    guidance:
        'PostgreSQL ownership could not be recovered within the allowed budget. '
        'Restore database reachability, then restart DartClaw.',
  );

  /// Reports an unsupported server encountered after reacquisition.
  static StorageConnectionException unsupportedVersion(String identity) => StorageConnectionException(
    operation: 'interlock recovery',
    databaseIdentity: identity,
    guidance: 'The reconnected server is older than PostgreSQL 14. Use PostgreSQL 14 or newer, then restart DartClaw.',
  );

  /// Reports an unexpected compatibility-gate failure without driver detail.
  static StorageConnectionException schemaFailure(String identity) => StorageConnectionException(
    operation: 'interlock recovery',
    databaseIdentity: identity,
    guidance: 'The PostgreSQL schema could not be revalidated. Correct the failed schema gate, then restart DartClaw.',
  );

  /// Notice for data left in an inactive store.
  static String abandoned(String safeIdentity) =>
      'Store $safeIdentity is abandoned by the selected backend. No data was transferred. '
      'Back it up, import it separately if needed, then decommission it.';

  /// Notice for an inactive PostgreSQL store with a current owner.
  static String inUse(String safeIdentity) =>
      'Store $safeIdentity is in use by another DartClaw serving instance. '
      'Stop that instance before inspecting or decommissioning the store.';

  /// Notice for a probe whose safe failure class is [reasonClass].
  static String couldNotVerify(String reasonClass) =>
      'Could not verify the inactive store: $reasonClass. '
      'Check the configured reference and database reachability before decommissioning it.';
}

/// Owns a database-wide PostgreSQL session lock for one serving process.
final class PostgresInterlock {
  /// Fixed production advisory-lock key.
  static const int defaultKey = 0x64617274636c6177;

  static const _recoveryRetryInterval = Duration(seconds: 1);
  static const _connectTimeout = Duration(seconds: 5);

  /// Creates an interlock with bounded ownership checks and recovery.
  new({
    this.key = defaultKey,
    this.checkInterval = const Duration(seconds: 60),
    this.recoveryBudget = const Duration(minutes: 10),
    this.verificationTimeout = _connectTimeout,
    this.drainTimeout = _connectTimeout,
    this.reconcile,
    DateTime Function()? clock,
    PostgresInterlockConnectionFactory? connectionFactory,
    PostgresRecoverySchemaGate? schemaGate,
  }) : _clock = clock ?? DateTime.now,
       _connectionFactory = connectionFactory ?? _openConnection,
       _schemaGate = schemaGate {
    if (checkInterval <= Duration.zero) {
      throw ArgumentError.value(checkInterval, 'checkInterval', 'must be positive');
    }
    if (recoveryBudget <= Duration.zero) {
      throw ArgumentError.value(recoveryBudget, 'recoveryBudget', 'must be positive');
    }
  }

  /// Advisory-lock key used by this instance.
  final int key;

  /// Interval between ownership checks.
  final Duration checkInterval;

  /// Maximum time spent trying to recover a lost owner session.
  final Duration recoveryBudget;

  /// Includes queueing behind the active transaction and the round trip.
  final Duration verificationTimeout;

  /// Time an admitted writer may finish before the session is forcibly retired.
  final Duration drainTimeout;

  /// Reconciles domain receipts after validation with ordinary admission closed.
  final Future<void> Function(PostgresBackend backend)? reconcile;

  final DateTime Function() _clock;
  final PostgresInterlockConnectionFactory _connectionFactory;
  final PostgresRecoverySchemaGate? _schemaGate;

  PostgresBackend? _backend;
  PostgresInterlockConnection? _connection;
  void Function(StorageException error)? _onFatalLoss;
  Timer? _ownershipTimer;
  Timer? _deadline;
  PostgresInterlockConnection? _candidate;
  bool _checkingOwnership = false;
  bool _shutdown = false;
  bool _fatalSignalled = false;

  final Object _zoneKey = Object();
  _WriterLane? _lane;
  _Admission? _admission;
  _Admission? _candidateAccess;

  /// Whether this writer has passed validation and can admit ordinary work.
  bool get isReady => !_shutdown && _admission?.lane.session.isOpen == true;

  /// Binds [action] and its async continuations to this writer.
  ///
  /// Call [checkAdmission] again before handing delayed work to an external system.
  T admit<T>(T Function() action) {
    checkAdmission();
    return runZoned(action, zoneValues: {_zoneKey: _capture(), PostgresInterlock: this});
  }

  /// The interlock that admitted this continuation, if it belongs to a verified server.
  static PostgresInterlock? get current => Zone.current[PostgresInterlock] as PostgresInterlock?;

  /// Whether this continuation still belongs to the active owner.
  bool get canDispatch => isReady && identical(Zone.current[_zoneKey] ?? _admission, _admission);

  T _bind<T>(T Function() action) => runZoned(action, zoneValues: {_zoneKey: _capture()});

  /// Refuses new work during recovery and expired work even after handover.
  void checkAdmission() {
    if (!isReady) throw _pending;
    _capture();
  }

  _Admission _capture() {
    final admitted = Zone.current[_zoneKey] as _Admission? ?? _admission;
    if (admitted != null) {
      _check(admitted);
      return admitted;
    }
    throw _pending;
  }

  StorageConnectionException get _pending =>
      PostgresStorageMessages.recoveryPending(_backend?.databaseIdentity ?? 'PostgreSQL');

  void _check(_Admission admitted) {
    if (_shutdown || !identical(admitted, _admission ?? _candidateAccess) || !admitted.lane.session.isOpen) {
      throw _pending;
    }
  }

  Future<void> _validate(PostgresInterlockConnection candidate, Future<void> Function() validate) async {
    final lane = _lane = _WriterLane(candidate);
    final access = _candidateAccess = _Admission(lane);
    try {
      await runZoned(() async {
        await validate();
        _check(access);
        await reconcile?.call(_backend!);
      }, zoneValues: {_zoneKey: access});
    } finally {
      _candidateAccess = null;
    }
    // An escaped transaction could otherwise carry its open BEGIN into ordinary admission.
    if (lane.drained != null) {
      _lane = null;
      lane.rejectWaiters(_pending);
      throw _pending;
    }
  }

  void _publish() {
    final lane = _lane!;
    _admission = _Admission(lane);
    _connection = lane.session;
    _observeClosure(lane.session);
    _startOwnershipChecks();
  }

  /// Opens the dedicated session and acquires exclusive serving ownership.
  Future<void> acquire({
    required PostgresBackend backend,
    required void Function(StorageException error) onFatalLoss,
    bool initialize = false,
  }) async {
    if (_backend != null || _connection != null) {
      throw StateError('PostgreSQL interlock is already acquired');
    }
    if (_shutdown) throw StateError('PostgreSQL interlock is shutting down');

    PostgresInterlockConnection? connection;
    try {
      connection = await _connectionFactory(backend.connectionPosture);
      if (!await connection.tryAcquire(key)) {
        throw PostgresStorageMessages.ownershipConflict(backend.databaseIdentity);
      }
      if (!connection.isOpen) {
        throw PostgresStorageMessages.ownershipConflict(backend.databaseIdentity);
      }
      _backend = backend;
      _onFatalLoss = onFatalLoss;
      await _validate(connection, () => backend._initialize(initialize));
      if (!await connection.owns(key) || !connection.isOpen || _shutdown) {
        throw PostgresStorageMessages.ownershipConflict(backend.databaseIdentity);
      }
      _publish();
    } on Object catch (failure) {
      await _closeQuietly(connection);
      if (failure is StorageException) rethrow;
      if (failure is pg.ServerException && _isAuthenticationFailure(failure.code)) rethrow;
      throw StorageConnectionException(
        operation: 'startup interlock',
        databaseIdentity: backend.databaseIdentity,
        guidance: 'PostgreSQL serving ownership could not be acquired. Check database reachability and try again.',
      );
    }
  }

  /// Prevents teardown-related connection closure from starting recovery.
  void beginShutdown() {
    if (_shutdown) return;
    _shutdown = true;
    _lane?.rejectWaiters(_pending);
    _deadline?.cancel();
    _deadline = null;
    _ownershipTimer?.cancel();
    _ownershipTimer = null;
  }

  /// Drains the current operation up to [drainTimeout], then retires its session.
  Future<void> release() => _release ??= _releaseSession();

  Future<void>? _release;

  Future<void> _releaseSession() async {
    beginShutdown();
    if (_candidate != null) {
      await _discardCandidate();
      return;
    }
    try {
      await _lane?.drained?.timeout(drainTimeout);
    } on TimeoutException {
      // The callback can finish later. Removing its session also fences COMMIT.
    }
    final session = _connection;
    _connection = null;
    _admission = null;
    _lane = null;
    await session?.close().timeout(_connectTimeout);
  }

  void _startOwnershipChecks() {
    _ownershipTimer?.cancel();
    _ownershipTimer = Timer.periodic(checkInterval, (_) => unawaited(_checkOwnership()));
  }

  void _observeClosure(PostgresInterlockConnection connection) {
    unawaited(
      connection.closed.then<void>(
        (_) => _onLost(connection),
        onError: (Object _, StackTrace _) => _onLost(connection),
      ),
    );
  }

  Future<void> _checkOwnership() async {
    if (_shutdown || _checkingOwnership || _deadline != null) return;
    final connection = _connection;
    if (connection == null) return;
    _checkingOwnership = true;
    try {
      final lane = _lane!;
      final owned = await lane
          .run(verificationTimeout, () async {
            if (!identical(_connection, connection) || _shutdown) return false;
            return connection.owns(key);
          })
          .timeout(verificationTimeout);
      if (!owned) _onLost(connection);
    } on Object {
      _onLost(connection);
    } finally {
      _checkingOwnership = false;
    }
  }

  void _onLost(PostgresInterlockConnection signal) {
    if (_shutdown || _deadline != null || !identical(signal, _connection)) return;
    final backend = _backend;
    if (backend == null) return;

    _admission = null;
    _lane?.rejectWaiters(_pending);
    _lane = null;
    _ownershipTimer?.cancel();
    _ownershipTimer = null;
    _connection = null;
    final started = _clock();
    _deadline = Timer(recoveryBudget, _expire);
    unawaited(_recover(signal, started));
  }

  bool get _recovering => !_shutdown && !_fatalSignalled && _deadline != null;

  bool _withinBudget(DateTime started) {
    if (!_recovering) return false;
    if (_clock().difference(started) < recoveryBudget) return true;
    _expire();
    return false;
  }

  Future<void> _recover(PostgresInterlockConnection previous, DateTime started) async {
    final backend = _backend!;
    await _closeQuietly(previous);
    while (_withinBudget(started)) {
      var checkingSchema = false;
      try {
        final candidate = await _connectionFactory(backend.connectionPosture);
        if (!_withinBudget(started)) {
          await _closeQuietly(candidate);
          return;
        }
        _candidate = candidate;
        final acquired = await candidate.tryAcquire(key);
        if (!_withinBudget(started)) return;
        if (!acquired) {
          _terminal(PostgresStorageMessages.competingHolder(backend.databaseIdentity));
          return;
        }
        final version = await candidate.serverVersion();
        if (!_withinBudget(started)) return;
        if (version < 140000) {
          _terminal(PostgresStorageMessages.unsupportedVersion(backend.databaseIdentity));
          return;
        }
        checkingSchema = true;
        await _schemaGate?.call(backend);
        if (!_withinBudget(started)) return;
        await _validate(candidate, backend._validateRecoverySchema);
        if (!_withinBudget(started)) return;
        checkingSchema = false;
        if (await candidate.owns(key) && _withinBudget(started) && candidate.isOpen) {
          _deadline!.cancel();
          _deadline = null;
          _candidate = null;
          _publish();
          return;
        }
      } on StorageException catch (error) {
        if (_candidate?.isOpen == true && error is! StorageUnknownOutcomeException) {
          _terminal(error);
          return;
        }
      } on Object {
        if (checkingSchema && _candidate?.isOpen == true) {
          _terminal(PostgresStorageMessages.schemaFailure(backend.databaseIdentity));
          return;
        }
      }
      await _discardCandidate();
      if (!_withinBudget(started)) return;
      await Future<void>.delayed(_recoveryRetryInterval);
    }
  }

  Future<void> _discardCandidate() async {
    final candidate = _candidate;
    if (candidate == null) return;
    _candidate = null;
    _candidateAccess = null;
    _lane?.rejectWaiters(_pending);
    _lane = null;
    await _closeQuietly(candidate);
  }

  void _expire() {
    _terminal(PostgresStorageMessages.recoveryBudgetExhausted(_backend!.databaseIdentity));
  }

  void _terminal(StorageException error) {
    if (_fatalSignalled || _shutdown) return;
    _fatalSignalled = true;
    _deadline?.cancel();
    _deadline = null;
    unawaited(_discardCandidate());
    _onFatalLoss!(error);
  }

  static Future<PostgresInterlockConnection> _openConnection(PostgresConnectionPosture posture) async {
    final connection = await pg.Connection.open(
      posture.endpoint,
      settings: pg.ConnectionSettings(
        // Keep the owner session identifiable in pg_stat_activity as application_name=dartclaw.
        applicationName: 'dartclaw',
        connectTimeout: _connectTimeout,
        sslMode: posture.sslMode,
      ),
    );
    try {
      if (posture.namespace case final namespace?) {
        await connection.execute('SET search_path TO "$namespace"', queryMode: pg.QueryMode.simple);
      }
      return _DriverInterlockConnection(connection);
    } on Object {
      await connection.close(force: true);
      rethrow;
    }
  }

  static Future<void> _closeQuietly(PostgresInterlockConnection? connection) async {
    try {
      await connection?.close();
    } on Object {
      // Ownership recovery cannot depend on cleanup of a session the driver already lost.
    }
  }
}

final class _Admission(final _WriterLane lane);

/// One lane per physical session. Revocation wakes waiters even when a transaction
/// callback is still waiting on application code.
final class _WriterLane(final PostgresInterlockConnection session) {
  pg.Connection get driver => (session as _DriverInterlockConnection)._connection;
  final Queue<Completer<void>> _waiting = Queue();
  Completer<void>? _drained;

  Future<void>? get drained => _drained?.future;

  Future<T> run<T>(Duration wait, Future<T> Function() action) async {
    if (_drained != null) {
      final turn = Completer<void>();
      _waiting.add(turn);
      try {
        await turn.future.timeout(wait);
      } on TimeoutException {
        _waiting.remove(turn);
        rethrow;
      }
    }
    _drained ??= Completer<void>();
    try {
      return await action();
    } finally {
      if (_waiting.isEmpty) {
        _drained!.complete();
        _drained = null;
      } else {
        _waiting.removeFirst().complete();
      }
    }
  }

  void rejectWaiters(StorageConnectionException error) {
    while (_waiting.isNotEmpty) {
      _waiting.removeFirst().completeError(error);
    }
  }
}

final class _DriverInterlockConnection implements PostgresInterlockConnection {
  new(this._connection);

  final pg.Connection _connection;

  @override
  bool get isOpen => _connection.isOpen;

  @override
  Future<void> get closed => _connection.closed;

  @override
  Future<bool> tryAcquire(int key) async {
    final result = await _connection.execute(
      pg.Sql(r'SELECT pg_try_advisory_lock($1) AS acquired', types: const [pg.Type.bigInteger]),
      parameters: [key],
    );
    return result.single.toColumnMap()['acquired'] == true;
  }

  @override
  Future<bool> owns(int key) async {
    final result = await _connection.execute(
      pg.Sql(
        r'''
          SELECT EXISTS (
            SELECT 1 FROM pg_locks
            WHERE locktype = 'advisory'
              AND classid = (($1::bigint >> 32) & 4294967295)::oid
              AND objid = ($1::bigint & 4294967295)::oid
              AND objsubid = 1
              AND pid = pg_backend_pid()
              AND granted
          ) AS owned
        ''',
        types: const [pg.Type.bigInteger],
      ),
      parameters: [key],
    );
    return result.single.toColumnMap()['owned'] == true;
  }

  @override
  Future<int> serverVersion() async {
    final result = await _connection.execute("SELECT current_setting('server_version_num')::integer AS version");
    return result.single.toColumnMap()['version'] as int;
  }

  @override
  Future<void> close() => _connection.close(force: true);
}
