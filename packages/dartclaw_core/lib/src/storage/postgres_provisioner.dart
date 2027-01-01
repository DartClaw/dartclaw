import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:postgres/postgres.dart' as pg;

import 'postgres_connection_posture.dart';

/// Environment variable naming a one-time administrator connection URL.
const postgresAdminUrlEnvVar = 'DARTCLAW_DATABASE_ADMIN_URL';

/// The administrator connection [PostgresProvisioner] uses once and discards.
///
/// Holds the administrator credential in memory only; nothing here persists,
/// logs, or prints it. [identity] is the only label safe to show.
final class PostgresAdminConnection {
  new _({
    required this.identity,
    required pg.Endpoint endpoint,
    required pg.SslMode sslMode,
    required this.runtimeHost,
    required this.runtimePort,
    required this.runtimeSslMode,
  }) : _endpoint = endpoint,
       _sslMode = sslMode;

  /// Parses an administrator URL under the same TLS posture as the runtime URL.
  ///
  /// The runtime role connects to the same host and port with the same
  /// `sslmode`.
  factory fromUrl(String url) {
    final posture = evaluatePostgresConnectionPosture(url, credentialRef: postgresAdminUrlEnvVar);
    final uri = Uri.parse(url);
    return PostgresAdminConnection._(
      identity: posture.databaseIdentity,
      endpoint: posture.endpoint,
      sslMode: posture.sslMode,
      runtimeHost: uri.host,
      runtimePort: posture.endpoint.port,
      runtimeSslMode: uri.queryParameters['sslmode'],
    );
  }

  /// The local server's Unix socket, authenticated as the OS user.
  ///
  /// This is the access a Homebrew install grants its user (`psql postgres`
  /// works). `PGHOST` (a socket directory), `PGPORT` and `PGUSER` override the
  /// defaults as they do for `psql`. A socket gives the runtime role nothing to
  /// connect to, so the runtime URL is TCP loopback without TLS, which the
  /// connection posture admits for loopback only.
  factory local(Map<String, String> environment, {bool Function(String path)? socketExists}) {
    final exists = socketExists ?? _socketExists;
    final port = int.tryParse(environment['PGPORT'] ?? '') ?? 5432;
    final pgHost = environment['PGHOST'];
    final directories = pgHost != null && pgHost.startsWith('/') ? [pgHost] : _defaultSocketDirectories;
    final socket = directories.map((dir) => '$dir/.s.PGSQL.$port').where(exists).firstOrNull;
    if (socket == null) {
      throw StorageConnectionException(
        operation: 'connect administrator',
        databaseIdentity: 'local socket on port $port',
        guidance:
            'No local PostgreSQL socket was found in ${directories.join(' or ')}. Start PostgreSQL 14+, '
            'or set $postgresAdminUrlEnvVar to an administrator connection URL.',
      );
    }
    final username = environment['PGUSER'] ?? environment['USER'] ?? environment['LOGNAME'];
    return PostgresAdminConnection._(
      identity: socket,
      endpoint: pg.Endpoint(host: socket, port: port, database: 'postgres', username: username, isUnixSocket: true),
      sslMode: pg.SslMode.disable,
      runtimeHost: '127.0.0.1',
      runtimePort: port,
      runtimeSslMode: 'disable',
    );
  }

  /// Safe label for diagnostics: a socket path or host, port and database.
  final String identity;

  /// Host the runtime role connects to.
  final String runtimeHost;

  /// Port the runtime role connects to.
  final int runtimePort;

  /// `sslmode` written into the runtime URL; `null` keeps the posture default.
  final String? runtimeSslMode;

  final pg.Endpoint _endpoint;
  final pg.SslMode _sslMode;

  static const _defaultSocketDirectories = ['/tmp', '/var/run/postgresql'];

  static bool _socketExists(String path) => FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound;

  Future<pg.Connection> _open({String? database}) async {
    final endpoint = pg.Endpoint(
      host: _endpoint.host,
      port: _endpoint.port,
      database: database ?? _endpoint.database,
      username: _endpoint.username,
      password: _endpoint.password,
      isUnixSocket: _endpoint.isUnixSocket,
    );
    try {
      return await pg.Connection.open(
        endpoint,
        settings: pg.ConnectionSettings(
          sslMode: _sslMode,
          connectTimeout: const Duration(seconds: 10),
          applicationName: 'dartclaw-init',
        ),
      );
    } on pg.ServerException catch (error) {
      throw _serverFailure(error, identity);
    } on Object {
      throw StorageConnectionException(
        operation: 'connect administrator',
        databaseIdentity: identity,
        guidance:
            'PostgreSQL is not reachable with this administrator connection. Check that the server is running, '
            'or set $postgresAdminUrlEnvVar to an administrator connection URL.',
      );
    }
  }
}

/// Outcome of [PostgresProvisioner.provision].
final class PostgresProvisioning {
  /// Creates a provisioning outcome.
  const new({required this.runtimeDsn, required this.databaseIdentity, required this.changes});

  /// Runtime-role connection URL, including its password. Store it as a secret.
  final String runtimeDsn;

  /// Safe host, port and database label for the runtime connection.
  final String databaseIdentity;

  /// What this run changed, such as `created role dartclaw`; empty when
  /// everything was already in place.
  final List<String> changes;

  @override
  String toString() => 'PostgresProvisioning($databaseIdentity, changes: $changes)';
}

/// Creates DartClaw's least-privilege runtime role, its database and schema.
///
/// The result is what the manual administrator script in
/// `docs/guide/postgresql.md` produces: a `NOSUPERUSER NOCREATEDB NOCREATEROLE
/// NOREPLICATION` login, a database and same-named schema it owns, and
/// `CREATE` on `public` revoked from `PUBLIC`. Application tables stay the
/// business of `PostgresSchemaGate`, run later as the runtime role.
final class PostgresProvisioner {
  /// Role, database and schema name. The schema matches the role so the
  /// default `"$user", public` search path selects it.
  static const defaultName = 'dartclaw';

  static final _namePattern = RegExp(r'^[a-z][a-z0-9_]{0,62}$');

  /// Provisions [name] through [admin], closing every administrator connection.
  ///
  /// Rerunning is safe. An existing restricted role is reused only together
  /// with [storedRuntimeDsn], its previously stored URL, unless
  /// [resetPassword] explicitly gives it a new one. An existing role with elevated attributes, or a database or schema
  /// owned by another role, is refused rather than adopted. Objects created by
  /// a run that then fails are dropped again. With [requireFresh], either an existing role or database
  /// refuses before administrator writes, including a password reset for a prior installation.
  static Future<PostgresProvisioning> provision(
    PostgresAdminConnection admin, {
    String name = defaultName,
    String? storedRuntimeDsn,
    bool resetPassword = false,
    bool requireFresh = false,
    Random? random,
  }) async {
    if (!_namePattern.hasMatch(name)) {
      throw ArgumentError.value(name, 'name', 'must match ${_namePattern.pattern}');
    }
    final runtimeIdentity = '${admin.runtimeHost}:${admin.runtimePort}/$name';
    final connection = await admin._open();
    final changes = <String>[];
    try {
      final version = await _single(connection, "SELECT current_setting('server_version_num')::integer AS v");
      if ((version!['v'] as int) < 140000) {
        throw StorageConnectionException(
          operation: 'server version',
          databaseIdentity: admin.identity,
          guidance: 'PostgreSQL 14 or newer is required.',
        );
      }
      final role = await _single(
        connection,
        'SELECT rolsuper, rolcreatedb, rolcreaterole, rolreplication, rolcanlogin FROM pg_roles WHERE rolname = @n',
        {'n': name},
      );
      final database = await _single(
        connection,
        'SELECT pg_get_userbyid(datdba) AS owner FROM pg_database WHERE datname = @n',
        {'n': name},
      );

      if (requireFresh && (role != null || database != null)) {
        throw _refusal(
          admin,
          'Role or database "$name" already exists. Preserve it and provision separate fresh stores, '
          'or restore matching protected files and database.',
        );
      }
      final reusePassword = role != null && !resetPassword;
      final String runtimeDsn;
      if (role != null) {
        final elevated = [
          for (final attribute in ['rolsuper', 'rolcreatedb', 'rolcreaterole', 'rolreplication'])
            if (role[attribute] == true) attribute,
        ];
        if (elevated.isNotEmpty || role['rolcanlogin'] != true) {
          throw _refusal(
            admin,
            'Role "$name" already exists but is not a restricted login role. Drop or restrict it, '
            'or provision manually (see docs/guide/postgresql.md).',
          );
        }
        if (reusePassword && storedRuntimeDsn == null) {
          throw _refusal(
            admin,
            'Role "$name" already exists, but this instance has no stored connection for it, and its password is '
            'never reset implicitly. Rerun with --reset-database-password to give it a new one, or store its '
            'existing URL with "dartclaw secrets set dartclaw-postgres --type api-key".',
          );
        }
      }
      if (reusePassword) {
        runtimeDsn = storedRuntimeDsn!;
      } else {
        runtimeDsn = _runtimeDsn(admin, name, _generatePassword(random ?? Random.secure()));
      }
      if (database != null && database['owner'] != name) {
        throw _refusal(admin, 'Database "$name" already exists and is owned by another role.');
      }

      try {
        if (!reusePassword) {
          final verifier = scramSha256Verifier(_passwordOf(runtimeDsn), random: random);
          if (role == null) {
            await _execute(
              connection,
              'CREATE ROLE "$name" LOGIN PASSWORD \'$verifier\' NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION',
              admin,
            );
            changes.add(_createdRole(name));
          } else {
            await _execute(connection, 'ALTER ROLE "$name" PASSWORD \'$verifier\'', admin);
            changes.add('reset the password of role $name');
          }
        }
        if (database == null) {
          await _execute(connection, 'CREATE DATABASE "$name" OWNER "$name"', admin);
          changes.add(_createdDatabase(name));
        }
        final applicationDatabase = await admin._open(database: name);
        try {
          final schema = await _single(
            applicationDatabase,
            'SELECT pg_get_userbyid(nspowner) AS owner FROM pg_namespace WHERE nspname = @n',
            {'n': name},
          );
          if (schema != null && schema['owner'] != name) {
            throw _refusal(admin, 'Schema "$name" already exists and is owned by another role.');
          }
          if (schema == null) {
            await _execute(applicationDatabase, 'CREATE SCHEMA "$name" AUTHORIZATION "$name"', admin);
            changes.add('created schema $name');
          }
          await _execute(applicationDatabase, 'REVOKE CREATE ON SCHEMA public FROM PUBLIC', admin);
        } finally {
          await applicationDatabase.close();
        }
      } on Object {
        await _rollback(connection, name, changes);
        rethrow;
      }
      return PostgresProvisioning(runtimeDsn: runtimeDsn, databaseIdentity: runtimeIdentity, changes: changes);
    } finally {
      await connection.close();
    }
  }

  /// SCRAM-SHA-256 verifier for [password] in PostgreSQL's stored format.
  ///
  /// `CREATE ROLE … PASSWORD` stores a verifier as-is, so the plaintext never
  /// reaches the server, where a failed statement would be written to its log.
  static String scramSha256Verifier(String password, {List<int>? salt, int iterations = 4096, Random? random}) {
    final rng = random ?? Random.secure();
    final saltBytes = salt ?? List<int>.generate(16, (_) => rng.nextInt(256));
    final prf = Hmac(sha256, utf8.encode(password));
    var block = prf.convert([...saltBytes, 0, 0, 0, 1]).bytes;
    final salted = List<int>.of(block);
    for (var i = 1; i < iterations; i++) {
      block = prf.convert(block).bytes;
      for (var j = 0; j < salted.length; j++) {
        salted[j] ^= block[j];
      }
    }
    final clientKey = Hmac(sha256, salted).convert(utf8.encode('Client Key')).bytes;
    final storedKey = sha256.convert(clientKey).bytes;
    final serverKey = Hmac(sha256, salted).convert(utf8.encode('Server Key')).bytes;
    return 'SCRAM-SHA-256\$$iterations:${base64.encode(saltBytes)}\$${base64.encode(storedKey)}:'
        '${base64.encode(serverKey)}';
  }

  static String _generatePassword(Random random) =>
      base64Url.encode(List<int>.generate(24, (_) => random.nextInt(256))).replaceAll('=', '');

  static String _runtimeDsn(PostgresAdminConnection admin, String name, String password) => Uri(
    scheme: 'postgresql',
    userInfo: '$name:$password',
    host: admin.runtimeHost,
    port: admin.runtimePort,
    path: '/$name',
    queryParameters: admin.runtimeSslMode == null ? null : {'sslmode': admin.runtimeSslMode},
  ).toString();

  static String _passwordOf(String dsn) {
    final userInfo = Uri.parse(dsn).userInfo;
    return Uri.decodeComponent(userInfo.substring(userInfo.indexOf(':') + 1));
  }

  static Future<Map<String, dynamic>?> _single(
    pg.Connection connection,
    String sql, [
    Map<String, Object?>? parameters,
  ]) async {
    final result = await connection.execute(pg.Sql.named(sql), parameters: parameters);
    return result.isEmpty ? null : result.first.toColumnMap();
  }

  static Future<void> _execute(pg.Connection connection, String sql, PostgresAdminConnection admin) async {
    try {
      await connection.execute(sql, queryMode: pg.QueryMode.simple);
    } on pg.ServerException catch (error) {
      throw _serverFailure(error, admin.identity);
    }
  }

  static String _createdRole(String name) => 'created role $name';

  static String _createdDatabase(String name) => 'created database $name';

  /// Best effort: the original failure is what the operator needs to see.
  static Future<void> _rollback(pg.Connection connection, String name, List<String> changes) async {
    for (final (change, sql) in [
      (_createdDatabase(name), 'DROP DATABASE IF EXISTS "$name"'),
      (_createdRole(name), 'DROP ROLE IF EXISTS "$name"'),
    ]) {
      if (!changes.contains(change)) continue;
      try {
        await connection.execute(sql, queryMode: pg.QueryMode.simple);
      } on Object {
        // Leave the object; the refusal on rerun names it.
      }
    }
    changes.clear();
  }

  static StorageException _refusal(PostgresAdminConnection admin, String guidance) =>
      StorageConnectionException(operation: 'provision', databaseIdentity: admin.identity, guidance: guidance);
}

StorageException _serverFailure(pg.ServerException error, String identity) {
  final guidance = switch (error.code) {
    '28P01' || '28000' => 'PostgreSQL rejected the administrator credentials.',
    '3D000' => 'The administrator database does not exist. Name an existing database, usually postgres.',
    '42501' =>
      'The administrator connection may not create roles or databases. Use a superuser connection, '
          'or provision manually (see docs/guide/postgresql.md).',
    _ => 'PostgreSQL refused the provisioning statement: ${error.message}',
  };
  return StorageQueryException(
    operation: 'provision',
    databaseIdentity: identity,
    guidance: guidance,
    sqlState: error.code,
  );
}
