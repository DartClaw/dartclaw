@Tags(['integration'])
library;

import 'dart:io';
import 'dart:math';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:postgres/postgres.dart';
import 'package:test/test.dart';

/// Proves provisioning against the disposable server behind
/// DARTCLAW_TEST_POSTGRES_URL, whose role must be a superuser. Each case uses
/// its own role/database name and drops both afterwards.
void main() {
  late String adminUrl;
  late Connection superuser;

  setUpAll(() async {
    final configured = Platform.environment['DARTCLAW_TEST_POSTGRES_URL'];
    if (configured == null || configured.isEmpty) throw StateError('DARTCLAW_TEST_POSTGRES_URL is required');
    final uri = Uri.parse(configured);
    adminUrl = uri.replace(path: '/postgres', queryParameters: {'sslmode': 'disable'}).toString();
    superuser = await Connection.openFromUrl(adminUrl);
  });

  tearDownAll(() => superuser.close());

  String uniqueName() => 'dc_prov_${DateTime.now().microsecondsSinceEpoch}_${Random().nextInt(1 << 16)}';

  Future<void> drop(String name) async {
    await superuser.execute('DROP DATABASE IF EXISTS "$name" WITH (FORCE)');
    await superuser.execute('DROP ROLE IF EXISTS "$name"');
  }

  Future<Map<String, dynamic>?> roleRow(String name) async {
    final rows = await superuser.execute(
      Sql.named(
        'SELECT rolsuper, rolcreatedb, rolcreaterole, rolreplication, rolcanlogin, rolpassword '
        'FROM pg_authid WHERE rolname = @n',
      ),
      parameters: {'n': name},
    );
    return rows.isEmpty ? null : rows.first.toColumnMap();
  }

  test('creates the least-privilege role, database and schema the runtime can bootstrap', () async {
    final name = uniqueName();
    addTearDown(() => drop(name));

    final result = await PostgresProvisioner.provision(PostgresAdminConnection.fromUrl(adminUrl), name: name);

    expect(result.changes, ['created role $name', 'created database $name', 'created schema $name']);
    final role = (await roleRow(name))!;
    expect(role['rolsuper'], isFalse);
    expect(role['rolcreatedb'], isFalse);
    expect(role['rolcreaterole'], isFalse);
    expect(role['rolreplication'], isFalse);
    expect(role['rolcanlogin'], isTrue);
    expect(role['rolpassword'] as String, startsWith(r'SCRAM-SHA-256$4096:'));

    final backend = await PostgresBackend.open(dsn: result.runtimeDsn, poolSize: 1, credentialRef: 'test');
    try {
      final identity = await backend.query('''
        SELECT current_user AS u, current_database() AS d, current_schema() AS s,
               pg_get_userbyid(n.nspowner) AS owner
        FROM pg_namespace n WHERE n.nspname = current_schema()
      ''');
      expect(identity.single, containsPair('u', name));
      expect(identity.single, containsPair('d', name));
      expect(identity.single, containsPair('s', name));
      expect(identity.single, containsPair('owner', name));
    } finally {
      await backend.close();
    }
    final root = await Directory.systemTemp.createTemp('provisioned-');
    addTearDown(() => root.delete(recursive: true));
    await (await _install(result.runtimeDsn, root, initialize: true)).close();

    final inDatabase = await Connection.openFromUrl(Uri.parse(adminUrl).replace(path: '/$name').toString());
    try {
      final publicCreate = await inDatabase.execute('''
        SELECT EXISTS (
          SELECT 1 FROM pg_namespace n, aclexplode(n.nspacl) a
          WHERE n.nspname = 'public' AND a.grantee = 0 AND a.privilege_type = 'CREATE'
        ) AS granted
      ''');
      expect(publicCreate.single.toColumnMap()['granted'], isFalse, reason: 'PUBLIC keeps no CREATE on public');
    } finally {
      await inDatabase.close();
    }
  });

  test('a rerun with the stored URL reuses everything and keeps the password', () async {
    final name = uniqueName();
    addTearDown(() => drop(name));
    final admin = PostgresAdminConnection.fromUrl(adminUrl);
    final first = await PostgresProvisioner.provision(admin, name: name);
    final verifier = (await roleRow(name))!['rolpassword'];

    final second = await PostgresProvisioner.provision(admin, name: name, storedRuntimeDsn: first.runtimeDsn);

    expect(second.changes, isEmpty);
    expect(second.runtimeDsn, first.runtimeDsn);
    expect((await roleRow(name))!['rolpassword'], verifier);
    final backend = await PostgresBackend.open(dsn: second.runtimeDsn, poolSize: 1, credentialRef: 'test');
    await backend.close();
  });

  test('an existing role without a stored URL refuses instead of resetting its password', () async {
    final name = uniqueName();
    addTearDown(() => drop(name));
    final admin = PostgresAdminConnection.fromUrl(adminUrl);
    await PostgresProvisioner.provision(admin, name: name);
    final verifier = (await roleRow(name))!['rolpassword'];

    await expectLater(
      PostgresProvisioner.provision(admin, name: name),
      throwsA(isA<StorageException>().having((error) => error.message, 'message', contains('already exists'))),
    );
    expect((await roleRow(name))!['rolpassword'], verifier);
  });

  test('fresh provisioning refuses an existing installation before resetting its role', () async {
    final name = uniqueName();
    addTearDown(() => drop(name));
    final admin = PostgresAdminConnection.fromUrl(adminUrl);
    final old = await PostgresProvisioner.provision(admin, name: name);
    final root = await Directory.systemTemp.createTemp('provisioned-');
    addTearDown(() => root.delete(recursive: true));
    await (await _install(old.runtimeDsn, root, initialize: true)).close();
    final verifier = (await roleRow(name))!['rolpassword'];
    for (final reset in [true, false]) {
      await expectLater(
        PostgresProvisioner.provision(
          admin,
          name: name,
          requireFresh: true,
          storedRuntimeDsn: old.runtimeDsn,
          resetPassword: reset,
        ),
        throwsA(isA<StorageException>().having((e) => e.message, 'recovery', contains('separate'))),
      );
      expect((await roleRow(name))!['rolpassword'], verifier);
      await (await _install(old.runtimeDsn, root)).close();
    }
  });

  test('an explicit reset gives an existing role a new working password', () async {
    final name = uniqueName();
    addTearDown(() => drop(name));
    final admin = PostgresAdminConnection.fromUrl(adminUrl);
    final first = await PostgresProvisioner.provision(admin, name: name);

    final reset = await PostgresProvisioner.provision(admin, name: name, resetPassword: true);

    expect(reset.changes, ['reset the password of role $name']);
    expect(reset.runtimeDsn, isNot(first.runtimeDsn));
    final backend = await PostgresBackend.open(dsn: reset.runtimeDsn, poolSize: 1, credentialRef: 'test');
    await backend.close();
    await expectLater(
      PostgresBackend.open(dsn: first.runtimeDsn, poolSize: 1, credentialRef: 'test'),
      throwsA(isA<StorageException>()),
    );
  });

  test('an existing superuser role is refused, not adopted', () async {
    final name = uniqueName();
    addTearDown(() => drop(name));
    await superuser.execute('CREATE ROLE "$name" LOGIN SUPERUSER');

    await expectLater(
      PostgresProvisioner.provision(
        PostgresAdminConnection.fromUrl(adminUrl),
        name: name,
        storedRuntimeDsn: 'postgresql://$name:x@127.0.0.1/$name?sslmode=disable',
      ),
      throwsA(
        isA<StorageException>().having((error) => error.message, 'message', contains('not a restricted login role')),
      ),
    );
  });

  test('an administrator without CREATEDB fails clearly and leaves nothing behind', () async {
    final name = uniqueName();
    final limited = '${name}_admin';
    addTearDown(() async {
      await drop(name);
      await superuser.execute('DROP ROLE IF EXISTS "$limited"');
    });
    await superuser.execute('CREATE ROLE "$limited" LOGIN PASSWORD \'LimitedAdminX9\' CREATEROLE');
    final limitedUrl = Uri.parse(adminUrl).replace(userInfo: '$limited:LimitedAdminX9').toString();

    await expectLater(
      PostgresProvisioner.provision(PostgresAdminConnection.fromUrl(limitedUrl), name: name),
      throwsA(isA<StorageQueryException>().having((error) => error.sqlState, 'sqlState', '42501')),
    );
    expect(await roleRow(name), isNull, reason: 'the role created before the failure is dropped again');
  });
}

Future<PostgresBackend> _install(String dsn, Directory root, {bool initialize = false}) => PostgresBackend.open(
  dsn: dsn,
  poolSize: 1,
  credentialRef: 'test',
  writer: PostgresInterlock(),
  installation: PostgresInstallation(root),
  initialize: initialize,
  onFatalLoss: (error) => throw error,
);
