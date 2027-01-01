import 'dart:io';
import 'dart:math';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:postgres/postgres.dart';

/// Runs [body] on a disposable namespace that holds a fresh server installation.
///
/// Set [installed] to false for a pooled connection to an empty namespace, as inspection and administration use it.
Future<T> withPostgresBackend<T>(
  Future<T> Function(PostgresBackend backend, String namespace) body, {
  GuardAuditLogger? auditLogger,
  String credentialRef = 'DARTCLAW_TEST_POSTGRES_URL',
  bool restrictedRole = false,
  bool installed = true,
  bool hybrid = false,
  PostgresInterlock? writer,
}) async {
  final dsn = _testDsn();
  final namespace = 'dc_test_${DateTime.now().microsecondsSinceEpoch}_${Random().nextInt(1 << 20)}';
  final admin = await Connection.openFromUrl(dsn);
  final root = await Directory.systemTemp.createTemp('postgres-live-');
  await admin.execute('CREATE SCHEMA "$namespace"');
  final role = '${namespace}_runtime';
  var roleCreated = false;
  PostgresBackend? backend;
  try {
    var backendDsn = dsn;
    if (restrictedRole) {
      const password = 'RestrictedVectorFixturePasswordX9';
      await admin.execute('CREATE ROLE "$role" LOGIN PASSWORD \'$password\' NOSUPERUSER NOCREATEDB NOCREATEROLE');
      roleCreated = true;
      await admin.execute('ALTER SCHEMA "$namespace" OWNER TO "$role"');
      backendDsn = Uri.parse(dsn).replace(userInfo: '$role:$password').toString();
    }
    backend = await PostgresBackend.open(
      dsn: backendDsn,
      poolSize: 3,
      namespace: namespace,
      auditLogger: auditLogger,
      credentialRef: credentialRef,
      writer: installed ? writer ?? PostgresInterlock(key: testInterlockKey()) : null,
      installation: installed ? PostgresInstallation(root, hybrid: hybrid) : null,
      initialize: installed,
      onFatalLoss: (error) => throw error,
    );
    return await body(backend, namespace);
  } finally {
    await backend?.close();
    await admin.execute('DROP SCHEMA IF EXISTS "$namespace" CASCADE');
    if (roleCreated) await admin.execute('DROP ROLE "$role"');
    await admin.close();
    await root.delete(recursive: true);
  }
}

/// Closes [previous], which [withPostgresBackend] installed in [namespace], and opens the same installation again.
Future<PostgresBackend> reopenPostgresBackend(PostgresBackend previous, String namespace) async {
  await previous.close();
  return PostgresBackend.open(
    dsn: _testDsn(),
    poolSize: 3,
    namespace: namespace,
    credentialRef: 'DARTCLAW_TEST_POSTGRES_URL',
    writer: PostgresInterlock(key: previous.writer!.key),
    installation: previous.installation,
    onFatalLoss: (error) => throw error,
  );
}

String _testDsn() {
  final configured = Platform.environment['DARTCLAW_TEST_POSTGRES_URL'];
  if (configured == null || configured.isEmpty) {
    throw StateError('DARTCLAW_TEST_POSTGRES_URL is required');
  }
  final uri = Uri.parse(configured);
  return uri.replace(queryParameters: {...uri.queryParameters, 'sslmode': 'disable'}).toString();
}

/// Session locks span the whole database, so installations sharing one need separate keys.
int testInterlockKey() {
  final nonce = DateTime.now().microsecondsSinceEpoch ^ Random().nextInt(1 << 30);
  return 0x6400000000000000 | (nonce & 0x00ffffffffffffff);
}

Future<Connection> openPostgresTestConnection(PostgresConnectionPosture posture, {required String namespace}) async {
  final connection = await Connection.open(posture.endpoint, settings: ConnectionSettings(sslMode: posture.sslMode));
  try {
    await connection.execute('SET search_path TO "$namespace"');
    return connection;
  } catch (_) {
    await connection.close();
    rethrow;
  }
}
