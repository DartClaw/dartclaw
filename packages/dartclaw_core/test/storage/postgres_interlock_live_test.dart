@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_core/src/storage/postgres_backend.dart' show PostgresInterlockConnection;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show PostgresWireCut, PostgresCut;
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'postgres_live_support.dart';

void main() {
  test('closes admission and retires the lock session on shutdown', () async {
    final observer = await _openObserver();
    addTearDown(observer.close);
    for (final drain in [true, false]) {
      final writer = PostgresInterlock(
        key: testInterlockKey(),
        drainTimeout: drain ? const Duration(seconds: 5) : Duration.zero,
      );
      await withPostgresBackend(
        (backend, namespace) async {
          await backend.execute('CREATE TABLE edits(id int PRIMARY KEY, pid int DEFAULT pg_backend_pid())');
          final former = await _holderPid(observer, writer.key);
          final held = Completer<void>();
          final finish = Completer<void>();
          final work = backend.transaction((tx) async {
            await tx.execute('INSERT INTO edits(id) VALUES (1)');
            held.complete();
            await finish.future;
            if (drain) await tx.execute('INSERT INTO edits(id) VALUES (2)');
          });
          await held.future;
          final queued = expectLater(backend.execute('INSERT INTO edits(id) VALUES (3)'), throwsA(_recoveryPending));
          final disposition = drain ? work : expectLater(work, throwsA(_recoveryPending));
          try {
            writer.beginShutdown();
            expect(writer.isReady, isFalse);
            await expectLater(backend.execute('INSERT INTO edits(id) VALUES (4)'), throwsA(_recoveryPending));
            await queued.timeout(const Duration(seconds: 1));
            Future<bool> compete() async =>
                (await observer.execute('SELECT pg_try_advisory_lock(${writer.key})')).single.single == true;
            expect(await compete(), isFalse);
            expect(await _holderPid(observer, writer.key), former);
            final closed = backend.close();
            if (drain) {
              finish.complete();
              await disposition;
            }
            await closed.timeout(const Duration(seconds: 5));
            for (var attempt = 0; !await compete(); attempt++) {
              if (attempt == 99) fail('successor could not acquire after shutdown');
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            expect(
              (await observer.execute('SELECT count(*)::int FROM pg_stat_activity WHERE pid=$former')).single.single,
              0,
            );
            if (!drain) {
              finish.complete();
              await disposition;
            }
            final rows = await observer.execute('SELECT id,pid FROM "$namespace".edits ORDER BY id');
            expect(
              [for (final row in rows) row.toList()],
              drain
                  ? [
                      [1, former],
                      [2, former],
                    ]
                  : isEmpty,
            );
            expect(writer.isReady, isFalse);
          } finally {
            if (!finish.isCompleted) finish.complete();
          }
        },
        writer: writer,
        restrictedRole: true,
      );
    }
  });

  test('reconciles database cuts by receipt without replay', () async {
    for (final cut in PostgresCut.values) {
      final proxy = await PostgresWireCut.listen(cut);
      final recovered = Completer<List<List<Object?>>>();
      final unblock = Completer<void>();
      final observer = await _openObserver();
      try {
        final writer = PostgresInterlock(
          key: testInterlockKey(),
          connectionFactory: (posture) => _openProxy(proxy, posture),
          reconcile: (candidate) async {
            if (!proxy.intercepted.isCompleted) return;
            final snapshot = await candidate.query('SELECT id, target, revision FROM receipts ORDER BY id');
            recovered.complete([for (final row in snapshot) row.values.toList()]);
            await unblock.future;
          },
        );
        await withPostgresBackend(
          (backend, namespace) async {
            await backend.execute('CREATE TABLE edits(id int PRIMARY KEY, target text, revision int)');
            await backend.execute('CREATE TABLE receipts(LIKE edits INCLUDING ALL)');
            final operation = cut.index + 1;
            final expected = <List<Object?>>[
              if (cut != PostgresCut.commitRequest) [operation, 'alpha', 5],
            ];
            const change = "INSERT INTO edits VALUES (?, 'alpha', 5)";
            var calls = 0;
            if (cut == PostgresCut.autocommitReply) proxy.arm();
            final dispatched = cut == PostgresCut.autocommitReply
                ? backend.execute('WITH change AS ($change RETURNING *) INSERT INTO receipts SELECT * FROM change', [
                    operation,
                  ])
                : backend.transaction<int>((tx) async {
                    calls++;
                    await tx.execute(change, [operation]);
                    await tx.execute('INSERT INTO receipts SELECT * FROM edits WHERE id = ?', [operation]);
                    proxy.arm();
                    return 1;
                  });
            final unknown = expectLater(dispatched, throwsA(isA<StorageUnknownOutcomeException>()));
            try {
              await proxy.intercepted.future.timeout(const Duration(seconds: 5));
              Future<List<List<Object?>>> read(String table) async {
                final rows = await observer.execute(
                  'SELECT id,target,revision FROM "$namespace".$table WHERE id = $operation',
                );
                return [for (final row in rows) row.toList()];
              }

              if (cut == PostgresCut.commitRequest) {
                final pid = await _holderPid(observer, writer.key);
                expect(
                  (await observer.execute('SELECT state FROM pg_stat_activity WHERE pid=$pid')).single.single,
                  'idle in transaction',
                );
              }
              expect(await read('receipts'), expected);
              expect(await read('edits'), expected);
              proxy.disconnect();
              await unknown;
              expect(await recovered.future.timeout(const Duration(seconds: 10)), expected);
              expect(writer.isReady, isFalse);
              await expectLater(backend.query('SELECT 1'), throwsA(_recoveryPending));
              expect(await read('receipts'), expected);
              expect(await read('edits'), expected);
              expect(calls, cut == PostgresCut.autocommitReply ? 0 : 1);
              expect(proxy.dispatches, 1);
              unblock.complete();
              await _waitUntilRecovered(backend);
              expect(await read('receipts'), expected);
            } finally {
              if (!unblock.isCompleted) unblock.complete();
              proxy.disconnect();
            }
          },
          writer: writer,
          restrictedRole: true,
        );
      } finally {
        if (!unblock.isCompleted) unblock.complete();
        await proxy.close();
        await observer.close();
      }
    }
  });

  test('rejects retired work before and after reopening', () async {
    final validating = Completer<void>();
    final validated = Completer<void>();
    final writer = PostgresInterlock(
      key: testInterlockKey(),
      schemaGate: (_) async {
        validating.complete();
        await validated.future;
      },
    );
    await withPostgresBackend(
      (backend, namespace) async {
        final observer = await _openObserver();
        addTearDown(observer.close);
        await backend.execute('CREATE SEQUENCE dispatch');
        await backend.execute("CREATE TABLE edits (id int PRIMARY KEY, call bigint DEFAULT nextval('dispatch'))");
        const write = 'INSERT INTO edits (id) VALUES (?)';
        final prepared = await backend.prepare(write);
        final held = Completer<void>();
        final finish = Completer<void>();
        final resume = Completer<void>();
        final escaped = Completer<void>();
        final retired = expectLater(
          backend.transaction<void>((tx) async {
            final inTx = await tx.prepare(write);
            await tx.execute(write, [1]);
            held.complete();
            await finish.future;
            await expectLater(tx.execute(write, [2]), throwsA(_recoveryPending));
            await expectLater(backend.execute(write, [3]), throwsA(_recoveryPending));
            await expectLater(inTx.execute([4]), throwsA(_recoveryPending));
            unawaited(
              escaped.future
                  .then((_) async {
                    await expectLater(backend.execute(write, [5]), throwsA(_recoveryPending));
                  })
                  .then(resume.complete, onError: resume.completeError),
            );
          }),
          throwsA(_recoveryPending),
        );
        await held.future;
        final delayed = Completer<void>();
        final continuation = writer.admit(() async {
          await delayed.future;
          await backend.execute(write, [6]);
        });
        var ran = false;
        final waiting = expectLater(backend.query('$write RETURNING id', [7]), throwsA(_recoveryPending));
        final queuedBody = expectLater(
          backend.transaction((tx) async {
            ran = true;
            await tx.execute(write, [8]);
          }),
          throwsA(_recoveryPending),
        );
        final old = await _holderPid(observer, writer.key);
        await observer.execute('SELECT pg_terminate_backend($old)');
        await validating.future.timeout(const Duration(seconds: 10));
        final replacement = await _holderPid(observer, writer.key);
        expect(replacement, isNot(old));
        Future<void> absent() async {
          expect(await observer.execute('SELECT * FROM "$namespace".edits'), isEmpty);
          expect((await observer.execute('SELECT last_value FROM "$namespace".dispatch')).single.single, 1);
        }

        await absent();
        await Future.wait([waiting, queuedBody]).timeout(const Duration(seconds: 2));
        expect(ran, isFalse);
        await expectLater(backend.execute(write, [9]), throwsA(_recoveryPending));
        validated.complete();
        await _waitUntilRecovered(backend);
        delayed.complete();
        await expectLater(continuation, throwsA(_recoveryPending));
        await expectLater(prepared.execute([10]), throwsA(_recoveryPending));
        finish.complete();
        await retired;
        escaped.complete();
        await resume.future;
        await absent();
        await backend.execute(write, [11]);
        final fresh = await backend.prepare(write);
        await fresh.execute([12]);
        expect((await observer.execute('SELECT id FROM "$namespace".edits ORDER BY id')).map((r) => r.single), [
          11,
          12,
        ]);
        await prepared.close();
        await fresh.close();
      },
      writer: writer,
      restrictedRole: true,
    );
  });

  // ADR-074 §1. A pooled path can appear atomic until the lock holder changes.
  test('runs general SQL and complete transactions on the lock holder', () async {
    final writer = PostgresInterlock(key: testInterlockKey());
    await withPostgresBackend(
      (backend, namespace) async {
        final observer = await _openObserver();
        addTearDown(observer.close);
        Future<List<List<Object?>>> read() async =>
            await observer.execute('SELECT id, pid, xid FROM "$namespace".writes ORDER BY id');
        await backend.execute(
          'CREATE TABLE writes (id integer PRIMARY KEY, pid int DEFAULT pg_backend_pid(), xid bigint DEFAULT txid_current())',
        );
        final pid = await _holderPid(observer, writer.key);
        const insert = 'INSERT INTO writes (id) VALUES (?)';
        const returning = '$insert RETURNING pid';
        await backend.execute(insert, [1]);
        expect((await backend.query(returning, [2])).single['pid'], pid);
        final write = await backend.prepare(insert);
        final readBack = await backend.prepare(returning);
        await write.execute([3]);
        expect((await readBack.query([4])).single['pid'], pid);
        final started = Completer<void>();
        final finish = Completer<void>();
        final pending = backend.transaction((tx) async {
          await tx.execute(insert, [5]);
          await backend.execute(insert, [6]);
          await write.execute([7]);
          await (await tx.prepare(insert)).execute([8]);
          expect((await (await backend.prepare(returning)).query([9])).single['pid'], pid);
          started.complete();
          await finish.future;
        });
        await started.future;
        final queued = backend.execute(insert, [10]);
        expect((await read()).map((row) => row.first), [1, 2, 3, 4]);
        finish.complete();
        await pending;
        await queued;
        await expectLater(
          backend.transaction<void>((tx) async {
            await tx.execute(insert, [11]);
            await backend.query(returning, [12]);
            await write.execute([13]);
            throw StateError('rollback');
          }),
          throwsStateError,
        );
        final rows = await read();
        expect(rows.map((row) => row.first), List.generate(10, (i) => i + 1));
        expect(rows.map((row) => row[1]), everyElement(pid));
        expect(rows.skip(4).take(5).map((row) => row.last), everyElement(rows[4].last));
        expect(rows.last.last, isNot(rows[4].last));
        await observer.execute('SELECT pg_terminate_backend($pid)');
        await _waitUntilRecovered(backend);
        final replacement = await _holderPid(observer, writer.key);
        expect(replacement, isNot(pid));
        expect((await backend.query(returning, [14])).single['pid'], replacement);
        expect((await read()).last.take(2), [14, replacement]);
      },
      writer: writer,
      restrictedRole: true,
    );
  });

  test('retires an open writer transaction at handover', () async {
    final validating = Completer<void>();
    final validated = Completer<void>();
    final interlock = PostgresInterlock(
      key: testInterlockKey(),
      schemaGate: (_) async {
        validating.complete();
        await validated.future;
      },
    );
    await withPostgresBackend(
      (backend, namespace) async {
        await backend.execute('CREATE TABLE receipts (writer integer NOT NULL)');
        final observer = await pg.Connection.openFromUrl(Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!);
        final written = Completer<int>();
        final finish = Completer<void>();
        try {
          final retired = backend.transaction<void>((tx) async {
            final row = await tx.query('INSERT INTO receipts VALUES (pg_backend_pid()) RETURNING writer');
            written.complete(row.single['writer'] as int);
            await finish.future;
          });
          final writer = await written.future.timeout(const Duration(seconds: 5));
          expect(writer, await _holderPid(observer, interlock.key));
          await observer.execute('SELECT pg_terminate_backend($writer)');
          await validating.future.timeout(const Duration(seconds: 10));
          final replacement = await _holderPid(observer, interlock.key);
          expect(replacement, isNot(writer));
          Future<List<int>> visible() async {
            final rows = await observer.execute('SELECT writer FROM "$namespace".receipts');
            return [for (final row in rows) row.single as int];
          }

          expect(await visible(), isEmpty);
          await expectLater(
            backend.execute('INSERT INTO receipts VALUES (pg_backend_pid())'),
            throwsA(_recoveryPending),
          );
          validated.complete();
          await _waitUntilRecovered(backend);
          final rejected = expectLater(retired, throwsA(isA<StorageException>()));
          finish.complete();
          await rejected;
          expect(await visible(), isEmpty);
          await backend.transaction((tx) => tx.execute('INSERT INTO receipts VALUES (pg_backend_pid())'));
          expect(await visible(), [replacement]);
        } finally {
          if (!finish.isCompleted) finish.complete();
          if (!validated.isCompleted) validated.complete();
          await observer.close();
        }
      },
      writer: interlock,
      restrictedRole: true,
    );
  });

  test('the session lock refuses a competitor and releases immediately', () async {
    final key = testInterlockKey();
    await withPostgresBackend((backend, namespace) async {
      final admin = await _openAdmin(backend);
      Future<PostgresBackend> compete() => PostgresBackend.open(
        dsn: Uri.parse(Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!)
            .replace(queryParameters: {'sslmode': 'disable'})
            .toString(),
        poolSize: 1,
        namespace: namespace,
        writer: PostgresInterlock(key: key),
        installation: backend.installation,
        onFatalLoss: (_) => fail('startup refusal is not recovery'),
      );
      try {
        expect(await _holderCount(admin, key), 1);
        final sessionsBeforeRefusal = await _applicationSessionCount(admin);

        await expectLater(
          compete(),
          throwsA(
            isA<StorageConnectionException>()
                .having((error) => error.message, 'message', contains('owns this PostgreSQL database'))
                .having(
                  (error) => '$error',
                  'rendering',
                  isNot(contains(backend.connectionPosture.endpoint.password!)),
                ),
          ),
        );
        expect(await _holderCount(admin, key), 1);
        expect(await _applicationSessionCount(admin), sessionsBeforeRefusal);

        await backend.close();
        expect(await _holderCount(admin, key), 0);
        final successor = await compete();
        expect(await _holderCount(admin, key), 1);
        await successor.close();
        expect(await _holderCount(admin, key), 0);
      } finally {
        await admin.close();
      }
    }, writer: PostgresInterlock(key: key));
  });

  test('terminated ownership quarantines every caller until version and schema pass', () async {
    final key = testInterlockKey();
    final schemaStarted = Completer<void>();
    final schemaRelease = Completer<void>();
    final interlock = PostgresInterlock(
      key: key,
      schemaGate: (_) async {
        schemaStarted.complete();
        await schemaRelease.future;
      },
    );
    await withPostgresBackend((backend, namespace) async {
      final memory = PostgresFtsIndex(backend, table: PostgresFtsTable.memoryChunks, language: 'english');
      final knowledge = TemporalKnowledgeGraphService(backend);
      final admin = await _openAdmin(backend);
      try {
        final catalogBefore = await _catalog(admin, namespace);
        final pid = await _holderPid(admin, key);
        expect(
          (await admin.execute('SELECT pg_terminate_backend($pid) AS terminated')).single.toColumnMap()['terminated'],
          isTrue,
        );
        await schemaStarted.future.timeout(const Duration(seconds: 10));

        var transactionBodyRan = false;
        final refused = <Future<void> Function()>[
          () async => backend.execute('DELETE FROM tasks'),
          () async => backend.query('SELECT 1'),
          () async => backend.query('INSERT INTO tasks DEFAULT VALUES RETURNING id'),
          () async => backend.prepare('SELECT 1'),
          () async => backend.transaction<void>((_) async => transactionBodyRan = true),
          () async => memory.search('anything', userId: 'owner'),
          () async => knowledge.allFacts(),
        ];
        for (final operation in refused) {
          await expectLater(operation, throwsA(_recoveryPending));
        }
        expect(transactionBodyRan, isFalse);
        expect(await _catalog(admin, namespace), catalogBefore);

        schemaRelease.complete();
        await _waitUntilRecovered(backend);
        final afterRecovery = await backend.prepare('SELECT 1 AS value');
        expect(await afterRecovery.query(), [
          {'value': 1},
        ]);
        await afterRecovery.close();
        expect(await backend.transaction((tx) => tx.query('SELECT 1 AS value')), [
          {'value': 1},
        ]);
        expect(await memory.search('anything', userId: 'owner'), isEmpty);
        expect(await knowledge.allFacts(), isEmpty);
        expect(await _catalog(admin, namespace), catalogBefore);

        await backend.close();
        expect(await _holderCount(admin, key), 0);
      } finally {
        await admin.close();
      }
    }, writer: interlock);
  });
}

final _recoveryPending = isA<StorageConnectionException>().having(
  (error) => error.message,
  'message',
  contains('ownership recovery is pending'),
);

Future<pg.Connection> _openAdmin(PostgresBackend backend) {
  return pg.Connection.open(
    backend.connectionPosture.endpoint,
    settings: pg.ConnectionSettings(sslMode: backend.connectionPosture.sslMode),
  );
}

Future<int> _holderCount(pg.Connection connection, int key) async {
  final result = await connection.execute('''
    SELECT COUNT(*)::integer AS count
    FROM pg_locks
    WHERE locktype = 'advisory'
      AND classid = ${_high(key)}::oid
      AND objid = ${_low(key)}::oid
      AND objsubid = 1
      AND granted
  ''');
  return result.single.toColumnMap()['count'] as int;
}

Future<int> _holderPid(pg.Connection connection, int key) async {
  final result = await connection.execute('''
    SELECT pid
    FROM pg_locks
    WHERE locktype = 'advisory'
      AND classid = ${_high(key)}::oid
      AND objid = ${_low(key)}::oid
      AND objsubid = 1
      AND granted
  ''');
  return result.single.toColumnMap()['pid'] as int;
}

Future<int> _applicationSessionCount(pg.Connection connection) async {
  final result = await connection.execute('''
    SELECT COUNT(*)::integer AS count
    FROM pg_stat_activity
    WHERE datname = current_database() AND application_name = 'dartclaw'
  ''');
  return result.single.toColumnMap()['count'] as int;
}

int _high(int key) => (key >> 32) & 0xffffffff;

int _low(int key) => key & 0xffffffff;

Future<List<Map<String, Object?>>> _catalog(pg.Connection connection, String namespace) async {
  final result = await connection.execute('''
    SELECT 'table' AS kind, table_name AS name, '' AS detail
    FROM information_schema.tables
    WHERE table_schema = '$namespace'
    UNION ALL
    SELECT 'column', table_name || '.' || column_name, data_type || ':' || is_nullable
    FROM information_schema.columns
    WHERE table_schema = '$namespace'
    UNION ALL
    SELECT 'index', indexname, indexdef
    FROM pg_indexes
    WHERE schemaname = '$namespace'
    ORDER BY kind, name
  ''');
  return result.map((row) => row.toColumnMap()).toList(growable: false);
}

Future<void> _waitUntilRecovered(PostgresBackend backend) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    try {
      await backend.query('SELECT 1');
      return;
    } on StorageConnectionException {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }
  fail('backend remained quarantined after the recovery schema gate passed');
}

Future<pg.Connection> _openObserver() => pg.Connection.openFromUrl(Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!);

Future<PostgresInterlockConnection> _openProxy(PostgresWireCut proxy, PostgresConnectionPosture posture) async {
  final endpoint = posture.endpoint;
  final target = pg.Endpoint(
    host: '127.0.0.1',
    port: proxy.port,
    database: endpoint.database,
    username: endpoint.username,
    password: endpoint.password,
  );
  final connection = await pg.Connection.open(target, settings: pg.ConnectionSettings(sslMode: posture.sslMode));
  if (posture.namespace case final namespace?) {
    await connection.execute('SET search_path TO "$namespace"', queryMode: pg.QueryMode.simple);
  }
  return PostgresInterlockConnection.driver(connection);
}
