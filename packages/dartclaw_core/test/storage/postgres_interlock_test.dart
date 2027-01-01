import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_core/src/storage/postgres_backend.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:fake_async/fake_async.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

void main() {
  test('shutdown prevents recovery from reopening admission', () async {
    for (final mode in ['drain', 'abort', 'recover']) {
      final initial = _WriterDriver();
      final candidate = _WriterDriver();
      final enter = Completer<void>();
      final finish = Completer<void>();
      var opens = 0;
      final writer = PostgresInterlock(
        drainTimeout: Duration.zero,
        connectionFactory: (_) async => PostgresInterlockConnection.driver(opens++ == 0 ? initial : candidate),
        reconcile: (backend) async {
          if (opens == 1) return;
          enter.complete();
          await finish.future;
          await expectLater(backend.execute('late'), throwsA(_recoveryPending));
        },
      );
      final backend = _backend(writer: writer);
      await writer.acquire(backend: backend, onFatalLoss: (error) => fail('$error'));
      Future<void>? aborted;
      switch (mode) {
        case 'drain':
          await backend.execute('SELECT 1');
          enter.complete();
        case 'abort':
          aborted = expectLater(
            backend.transaction<void>((tx) async {
              await tx.execute('SELECT 1');
              enter.complete();
              await finish.future;
            }),
            throwsA(_recoveryPending),
          );
        case 'recover':
          await initial.closeFromServer();
      }
      await enter.future;
      writer.beginShutdown();
      await writer.release().timeout(const Duration(seconds: 1));
      expect(writer.isReady, isFalse);
      finish.complete();
      await aborted;
      await Future<void>.delayed(Duration.zero);
      expect(opens, mode == 'recover' ? 2 : 1);
      expect(initial.commands, switch (mode) {
        'drain' => ['SQL'],
        'abort' => ['BEGIN', 'SQL'],
        _ => isEmpty,
      });
      expect(initial.closes, 1);
      expect(candidate.closes, mode == 'recover' ? 1 : 0);
      expect(candidate.commands, isEmpty);
      expect(writer.isReady, isFalse);
      await backend.close();
    }
  });

  test('expires recovery at the original deadline across phases and retries', () {
    for (final phase in ['retire', 'connect', 'acquire', 'version', 'validate', 'reconcile', 'confirm']) {
      fakeAsync((async) {
        final barrier = Completer<void>();
        final previous = _WriterDriver();
        final candidate = _WriterDriver();
        final fatal = <StorageException>[];
        var attempts = 0;
        var blocked = false;
        Future<void> pause(String step) async {
          if (step != phase) return;
          blocked = true;
          await barrier.future;
        }

        final origin = DateTime.utc(2026);
        final writer = PostgresInterlock(
          clock: () => origin.add(async.elapsed),
          connectionFactory: (_) async {
            attempts++;
            if (attempts == 1) return PostgresInterlockConnection.driver(previous);
            if (attempts < 4) throw const SocketException('transient');
            await pause('connect');
            return PostgresInterlockConnection.driver(candidate);
          },
          reconcile: (backend) async {
            if (attempts == 1) return;
            await pause('reconcile');
            await backend.execute('after reconciliation');
          },
        );
        final backend = _backend(
          writer: writer,
          recoverySchemaValidationForTesting: (candidate) async {
            await pause('validate');
            await candidate.execute('after validation');
          },
        );
        unawaited(writer.acquire(backend: backend, onFatalLoss: fatal.add));
        async.flushMicrotasks();
        previous.beforeClose = () => pause('retire');
        candidate.beforeAcquire = () => pause('acquire');
        candidate.beforeVersion = () => pause('version');
        candidate.beforeConfirmation = () => pause('confirm');
        unawaited(previous.closeFromServer());
        async.flushMicrotasks();
        async.elapse(const Duration(minutes: 9, seconds: 59, milliseconds: 999));
        expect(blocked, isTrue, reason: phase);
        expect(writer.isReady, isFalse);
        expect(fatal, isEmpty);
        final dispatched = candidate.commands.toList();
        async.elapse(const Duration(milliseconds: 1));
        expect(fatal.single.message, contains('allowed budget'), reason: phase);
        expect(writer.isReady, isFalse);
        expect(candidate.isOpen, phase == 'retire' || phase == 'connect');
        barrier.complete();
        async.elapse(const Duration(minutes: 1));
        expect(fatal, hasLength(1));
        expect(candidate.commands, dispatched);
        expect(candidate.probes, phase == 'confirm' ? 1 : 0);
        expect(candidate.acquired, phase != 'connect' && phase != 'retire');
        expect(candidate.closes, phase == 'retire' ? 0 : 1);
        expect(writer.isReady, isFalse);
        expect(attempts, phase == 'retire' ? 1 : 4);
        unawaited(backend.close());
        async.flushMicrotasks();
      });
    }
  });

  test('a late BEGIN reply cannot start a callback after forced retirement', () async {
    final session = _WriterDriver();
    final begin = Completer<void>();
    final reply = Completer<void>();
    session.beforeBegin = () {
      begin.complete();
      return reply.future;
    };
    final writer = PostgresInterlock(
      drainTimeout: Duration.zero,
      connectionFactory: (_) async => PostgresInterlockConnection.driver(session),
    );
    final backend = _backend(writer: writer);
    await writer.acquire(backend: backend, onFatalLoss: (error) => fail('$error'));
    var started = false;
    final refused = expectLater(backend.transaction<void>((tx) async => started = true), throwsA(_recoveryPending));
    await begin.future;
    await writer.release();
    reply.complete();
    await refused;
    expect(started, isFalse);
    expect(session.commands, ['BEGIN']);
    await backend.close();
  });

  test('rejects a candidate with a transaction still running after reconciliation', () async {
    final session = _WriterDriver();
    final written = Completer<void>();
    final finish = Completer<void>();
    late Future<void> escaped;
    final writer = PostgresInterlock(
      connectionFactory: (_) async => PostgresInterlockConnection.driver(session),
      reconcile: (candidate) async {
        escaped = expectLater(
          candidate.transaction<void>((tx) async {
            await tx.execute('recover');
            written.complete();
            await finish.future;
          }),
          throwsA(_recoveryPending),
        );
        await written.future;
      },
    );
    final backend = _backend(writer: writer);
    addTearDown(backend.close);
    try {
      await expectLater(
        writer.acquire(backend: backend, onFatalLoss: (error) => fail('$error')),
        throwsA(_recoveryPending),
      );
    } finally {
      finish.complete();
      await escaped;
    }
    expect(session.commands, ['BEGIN', 'SQL']);
    expect(session.probes, 0);
    expect(session.isOpen, isFalse);
    expect(writer.isReady, isFalse);
  });

  test('requires validation reconciliation and final ownership before reopening', () async {
    final sessions = [_WriterDriver(), _WriterDriver(ownsLock: false), _WriterDriver()];
    final validate = Completer<void>();
    final validated = Completer<void>();
    final reconcile = Completer<void>();
    final reconciled = Completer<void>();
    final retry = Completer<void>();
    final retried = Completer<void>();
    final escaped = <Future<void> Function()>[];
    var opens = 0;
    var validations = 0;
    var calls = 0;
    final writer = PostgresInterlock(
      connectionFactory: (_) async => PostgresInterlockConnection.driver(sessions[opens++]),
      reconcile: (candidate) async {
        calls++;
        if (calls == 1) return;
        expect(validations, calls - 1);
        expect(candidate.writer!.isReady, isFalse);
        expect(candidate.writer!.checkAdmission, throwsA(_recoveryPending));
        expect(() => candidate.writer!.admit(() => true), throwsA(_recoveryPending));
        await candidate.execute('recover');
        final permit = await candidate.prepare('verify');
        escaped.add(
          Zone.current.bindCallback(() async {
            await expectLater(candidate.execute('stale'), throwsA(_recoveryPending));
            await expectLater(permit.execute(), throwsA(_recoveryPending));
          }),
        );
        if (calls == 2) {
          reconcile.complete();
          await reconciled.future;
        } else {
          retry.complete();
          await retried.future;
        }
      },
    );
    final backend = _backend(
      writer: writer,
      recoverySchemaValidationForTesting: (candidate) async {
        validations++;
        await candidate.execute('validate');
        if (validations == 1) {
          validate.complete();
          await validated.future;
        }
      },
    );
    addTearDown(backend.close);
    await writer.acquire(backend: backend, onFatalLoss: (error) => fail('$error'));
    expect(writer.isReady, isTrue);
    expect(sessions.first.probes, 1);
    await sessions.first.close();
    await validate.future;
    expect(writer.isReady, isFalse);
    await expectLater(backend.execute('public'), throwsA(_recoveryPending));
    expect(calls, 1);
    validated.complete();
    await reconcile.future;
    await expectLater(backend.execute('public'), throwsA(_recoveryPending));
    expect(sessions[1].commands, ['SQL', 'SQL']);
    reconciled.complete();
    await retry.future.timeout(const Duration(seconds: 3));
    expect(sessions[1].closes, 1);
    expect(sessions[1].probes, 1);
    await escaped.first();
    await expectLater(backend.execute('public'), throwsA(_recoveryPending));
    retried.complete();
    await _waitUntilUsable(backend);
    expect(writer.isReady, isTrue);
    await escaped.last();
    expect(sessions[2].probes, 1);
    await backend.execute('fresh');
    expect(sessions[2].commands, ['SQL', 'SQL', 'SQL']);
    expect(opens, 3);
  });

  // ADR-074 §2. Hold the lane and the ownership probe separately to identify which bound fired.
  test('bounds queue and verification waits independently', () {
    for (final busy in [true, false]) {
      fakeAsync((async) {
        final blocked = Completer<void>();
        final owner = _WriterDriver();
        final replacement = _WriterDriver();
        var opens = 0;
        final writer = PostgresInterlock(
          checkInterval: const Duration(minutes: 1),
          verificationTimeout: const Duration(seconds: 5),
          connectionFactory: (_) async => PostgresInterlockConnection.driver(opens++ == 0 ? owner : replacement),
        );
        final backend = _backend(writer: writer);
        unawaited(writer.acquire(backend: backend, onFatalLoss: (error) => fail('$error')));
        async.flushMicrotasks();
        if (busy) {
          final first = Completer<void>();
          unawaited(backend.transaction<void>((tx) => first.future));
          async.flushMicrotasks();
          var expired = false;
          unawaited(
            backend
                .execute('INSERT INTO receipts VALUES (1)')
                .then<void>(
                  (_) => fail('the expired operation ran'),
                  onError: (Object error) {
                    expect(error, isA<StoragePoolExhaustedException>());
                    expired = true;
                  },
                ),
          );
          async.elapse(const Duration(seconds: 30));
          expect(expired, isTrue);
          expect(writer.isReady, isTrue);
          expect(opens, 1);
          first.complete();
          async.flushMicrotasks();
          expect(owner.commands, ['BEGIN', 'COMMIT']);
          unawaited(
            expectLater(
              backend.transaction<void>((tx) async {
                await tx.execute('SELECT 1');
                await blocked.future;
              }),
              throwsA(_recoveryPending),
            ),
          );
          async.flushMicrotasks();
        } else {
          owner.probe = blocked;
        }
        async.elapse(const Duration(minutes: 1) - async.elapsed);
        expect(owner.probes, busy ? 1 : 2);
        async.elapse(const Duration(seconds: 4, milliseconds: 999));
        expect(opens, 1);
        async.elapse(const Duration(milliseconds: 1));
        expect(opens, 2);
        expect(owner.closes, 1);
        expect(writer.isReady, isTrue);
        blocked.complete();
        async.flushMicrotasks();
        expect(owner.commands, busy ? ['BEGIN', 'COMMIT', 'BEGIN', 'SQL'] : isEmpty);
        expect(replacement.commands, isEmpty);
        expect(opens, 2);
        unawaited(backend.close());
        async.flushMicrotasks();
      });
    }
  });

  test('a competing startup owner refuses safely and closes its session', () async {
    const secret = 'DistinctiveInterlockPasswordX9';
    final session = _WriterDriver(acquires: false);
    final writer = PostgresInterlock(connectionFactory: (_) async => PostgresInterlockConnection.driver(session));
    final backend = _backend(writer: writer, secret: secret);

    await expectLater(
      () => writer.acquire(backend: backend, onFatalLoss: (_) {}),
      throwsA(
        isA<StorageConnectionException>()
            .having((error) => error.message, 'message', contains('owns this PostgreSQL database'))
            .having((error) => error.message, 'message', contains('Stop the other instance'))
            .having((error) => '$error', 'rendering', isNot(contains(secret)))
            .having((error) => '$error', 'rendering', isNot(contains('runtime_user'))),
      ),
    );

    expect(session.closes, 1);
  });

  test('both loss signals share one recovery and all APIs wait for all three gates', () async {
    final ownership = Completer<void>();
    final ownershipStarted = Completer<void>();
    final initial = _WriterDriver();
    final versionStarted = Completer<void>();
    final version = Completer<void>();
    final recovered = _WriterDriver()
      ..beforeVersion = () {
        versionStarted.complete();
        return version.future;
      };
    final schemaStarted = Completer<void>();
    final schemaRelease = Completer<void>();
    var opens = 0;
    var schemaCalls = 0;
    var validations = 0;
    final writer = PostgresInterlock(
      checkInterval: const Duration(milliseconds: 1),
      connectionFactory: (_) async => PostgresInterlockConnection.driver(opens++ == 0 ? initial : recovered),
      schemaGate: (candidate) async {
        schemaCalls++;
        await expectLater(() => candidate.query('SELECT 1'), throwsA(_recoveryPending));
        schemaStarted.complete();
        await schemaRelease.future;
      },
    );
    final backend = _backend(writer: writer, recoverySchemaValidationForTesting: (_) async => validations++);
    initial.beforeConfirmation = () async {
      if (initial.probes == 1) return;
      initial.ownsLock = false;
      ownershipStarted.complete();
      await ownership.future;
    };
    await writer.acquire(backend: backend, onFatalLoss: (_) => fail('recovery must not be terminal'));
    final existingStatement = await backend.prepare('SELECT 1');
    await ownershipStarted.future.timeout(const Duration(seconds: 1));
    await initial.closeFromServer();
    ownership.complete();

    await versionStarted.future.timeout(const Duration(seconds: 1));
    expect(opens, 2);
    expect(schemaCalls, 0);
    await _expectQuarantined(backend, existingStatement);

    version.complete();
    await schemaStarted.future.timeout(const Duration(seconds: 1));
    expect(schemaCalls, 1);
    expect(validations, 0);
    await _expectQuarantined(backend, existingStatement);

    schemaRelease.complete();
    await _waitUntilUsable(backend);
    expect(opens, 2);
    expect(validations, 1);
    expect([...initial.commands, ...recovered.commands], isEmpty);
    await backend.close();
  });

  for (final testCase in _terminalCases) {
    test('${testCase.name} is terminal and leaves dispatch quarantined', () async {
      final initial = _WriterDriver();
      final recovered = _WriterDriver(acquires: testCase.acquired, version: testCase.version);
      final fatal = Completer<StorageException>();
      var fatalCount = 0;
      var opens = 0;
      final writer = PostgresInterlock(
        connectionFactory: (_) async => PostgresInterlockConnection.driver(opens++ == 0 ? initial : recovered),
        schemaGate: (_) async {
          final error = testCase.schemaError;
          if (error != null) throw error;
        },
      );
      final backend = _backend(writer: writer);
      await writer.acquire(
        backend: backend,
        onFatalLoss: (error) {
          fatalCount++;
          if (!fatal.isCompleted) fatal.complete(error);
        },
      );
      await initial.closeFromServer();
      final error = await fatal.future.timeout(const Duration(seconds: 1));

      expect('$error', contains(testCase.expected));
      expect(fatalCount, 1);
      await expectLater(() => backend.query('SELECT 1'), throwsA(_recoveryPending));
      await Future<void>.delayed(Duration.zero);
      expect(fatalCount, 1);
      expect(recovered.commands, isEmpty);
      expect(recovered.isOpen, isFalse);
      await backend.close();
    });
  }

  test('an exhausted recovery budget signals fatal loss exactly once', () {
    fakeAsync((async) {
      final initial = _WriterDriver();
      var opens = 0;
      var fatalCount = 0;
      StorageException? fatalError;
      final origin = DateTime.utc(2026);
      final interlock = PostgresInterlock(
        checkInterval: const Duration(minutes: 1),
        recoveryBudget: const Duration(seconds: 3),
        clock: () => origin.add(async.elapsed),
        connectionFactory: (_) async {
          opens++;
          if (opens == 1) return PostgresInterlockConnection.driver(initial);
          throw StateError('unreachable fixture');
        },
      );
      final backend = _backend(writer: interlock);

      unawaited(
        interlock.acquire(
          backend: backend,
          onFatalLoss: (error) {
            fatalCount++;
            fatalError = error;
          },
        ),
      );
      async.flushMicrotasks();
      unawaited(initial.closeFromServer());
      async.flushMicrotasks();

      async.elapse(const Duration(seconds: 2, milliseconds: 999));
      expect(fatalCount, 0);
      async.elapse(const Duration(milliseconds: 1));
      async.flushMicrotasks();
      expect(fatalCount, 1);
      expect('$fatalError', contains('allowed budget'));
      expect(opens, 4);

      async.elapse(const Duration(minutes: 1));
      async.flushMicrotasks();
      expect(fatalCount, 1);
      expect(initial.commands, isEmpty);
      unawaited(backend.close());
      async.flushMicrotasks();
    });
  });

  test('shutdown suppresses connection-loss recovery', () async {
    final session = _WriterDriver();
    var opens = 0;
    final writer = PostgresInterlock(
      checkInterval: const Duration(milliseconds: 1),
      connectionFactory: (_) async {
        opens++;
        return PostgresInterlockConnection.driver(session);
      },
    );
    final backend = _backend(writer: writer);

    await writer.acquire(backend: backend, onFatalLoss: (_) => fail('shutdown must not recover'));
    writer.beginShutdown();
    await session.closeFromServer();
    await backend.close();
    await Future<void>.delayed(const Duration(milliseconds: 2));

    expect(opens, 1);
  });

  test('store-probe messages use safe identities and remediation', () {
    const secret = 'postgresql://runtime_user:DistinctiveSecret@db.example/app';
    for (final message in [
      PostgresStorageMessages.abandoned('db.example:5432/app'),
      PostgresStorageMessages.inUse('db.example:5432/app'),
      PostgresStorageMessages.couldNotVerify('unreachable'),
    ]) {
      expect(message, isNot(contains(secret)));
    }
    expect(
      PostgresStorageMessages.abandoned('local.db'),
      allOf(contains('No data was transferred'), contains('decommission')),
    );
    expect(PostgresStorageMessages.inUse('db'), contains('in use'));
    expect(PostgresStorageMessages.couldNotVerify('unreachable'), contains('Could not verify'));
  });
}

final _recoveryPending = isA<StorageConnectionException>().having(
  (error) => error.message,
  'message',
  contains('ownership recovery is pending'),
);

Future<void> _expectQuarantined(PostgresBackend backend, DatabaseStatement statement) async {
  var transactionBodyRan = false;
  final calls = <Future<void> Function()>[
    () async => backend.execute('DELETE FROM tasks'),
    () async => backend.query('SELECT 1'),
    () async => backend.query('INSERT INTO tasks DEFAULT VALUES RETURNING id'),
    () async => backend.prepare('SELECT 1'),
    () async => backend.transaction<void>((_) async => transactionBodyRan = true),
    () async => statement.execute(),
    () async => statement.query(),
  ];
  for (final call in calls) {
    await expectLater(call, throwsA(_recoveryPending));
  }
  expect(transactionBodyRan, isFalse);
}

Future<void> _waitUntilUsable(PostgresBackend backend) async {
  for (var attempt = 0; attempt < 20; attempt++) {
    try {
      final statement = await backend.prepare('SELECT 1');
      await statement.close();
      return;
    } on StorageConnectionException {
      await Future<void>.delayed(Duration.zero);
    }
  }
  fail('backend remained quarantined after recovery gates passed');
}

PostgresBackend _backend({
  required PostgresInterlock writer,
  String secret = 'fixture-password',
  Future<void> Function(PostgresBackend backend)? recoverySchemaValidationForTesting,
}) {
  return PostgresBackend.forTesting(
    writer: writer,
    recoverySchemaValidationForTesting: recoverySchemaValidationForTesting ?? (_) async {},
    connectionPosture: PostgresConnectionPosture(
      endpoint: pg.Endpoint(
        host: 'db.example.com',
        port: 5432,
        database: 'app',
        username: 'runtime_user',
        password: secret,
      ),
      sslMode: pg.SslMode.verifyFull,
      databaseIdentity: 'db.example.com:5432/app/dc_test',
      credentialRef: 'database-main',
    ),
  );
}

final _terminalCases = <({String name, bool acquired, int version, StorageException? schemaError, String expected})>[
  (
    name: 'a competing recovery holder',
    acquired: false,
    version: 140000,
    schemaError: null,
    expected: 'Another DartClaw serving instance acquired',
  ),
  (
    name: 'an unsupported recovery server',
    acquired: true,
    version: 130000,
    schemaError: null,
    expected: 'older than PostgreSQL 14',
  ),
  (
    name: 'an incompatible recovery schema',
    acquired: true,
    version: 140000,
    schemaError: SchemaIncompatibleException(
      storeName: 'db.example.com:5432/app/dc_test',
      foundEpoch: '1',
      expectedEpoch: 2,
      differences: const ['unsupported schema epoch 1'],
      action: 'Restore a compatible database, then restart DartClaw.',
    ),
    expected: 'incompatible',
  ),
];

final class _WriterDriver implements pg.Connection {
  new({this.acquires = true, this.ownsLock = true, this.version = 140000});
  final bool acquires;

  bool ownsLock;
  final int version;
  final List<String> commands = [];
  final Completer<void> _closed = Completer<void>();
  Completer<void>? probe;
  Future<void> Function()? beforeAcquire;
  Future<void> Function()? beforeBegin;
  Future<void> Function()? beforeVersion;
  Future<void> Function()? beforeClose;
  Future<void> Function()? beforeConfirmation;
  int probes = 0;
  int closes = 0;
  bool acquired = false;

  @override
  bool get isOpen => !_closed.isCompleted;

  @override
  Future<void> get closed => _closed.future;

  Future<void> closeFromServer() async {
    if (isOpen) _closed.complete();
  }

  @override
  Future<void> close({bool force = false}) async {
    closes++;
    await beforeClose?.call();
    await closeFromServer();
  }

  @override
  Future<pg.Result> execute(
    Object query, {
    Object? parameters,
    bool ignoreRows = false,
    pg.QueryMode? queryMode,
    Duration? timeout,
  }) async {
    String? name;
    Object? value;
    if (query is pg.Sql &&
        parameters is List &&
        parameters.length == 1 &&
        parameters.single == PostgresInterlock.defaultKey) {
      if (acquired) {
        name = 'owned';
        probes++;
        await beforeConfirmation?.call();
        await probe?.future;
        value = ownsLock;
      } else {
        name = 'acquired';
        await beforeAcquire?.call();
        acquired = acquires;
        value = acquires;
      }
    } else if (query is String && query.contains('server_version_num')) {
      await beforeVersion?.call();
      name = 'version';
      value = version;
    } else {
      commands.add(query is String ? query : 'SQL');
      if (query == 'BEGIN') await beforeBegin?.call();
    }
    final schema = pg.ResultSchema([
      if (name != null) pg.ResultSchemaColumn(typeOid: 0, type: pg.Type.unspecified, columnName: name),
    ]);
    return pg.Result(
      rows: [
        if (name != null) pg.ResultRow(values: [value], schema: schema),
      ],
      affectedRows: 0,
      schema: schema,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
