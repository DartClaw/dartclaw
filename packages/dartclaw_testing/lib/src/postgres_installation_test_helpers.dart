import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

/// Disposable databases and restricted runtime credentials for installation proofs.
final class TestPostgresInstallation {
  new _(this._admin, this.root, this._url, this._role, this._cleanUp);

  final PostgresBackend _admin;
  final void Function(Future<void> Function()) _cleanUp;
  final Directory root;
  final Uri _url;
  final String _role;
  final _databases = <String>[];
  final fatal = Completer<StorageException>();
  late final String dsn;

  static Future<TestPostgresInstallation> create(
    void Function(Future<void> Function()) cleanUp, {
    bool hybrid = false,
  }) async {
    final url = Uri.parse(Platform.environment['DARTCLAW_TEST_POSTGRES_URL']!)
        .replace(queryParameters: {'sslmode': 'disable'});
    final admin = await PostgresBackend.open(dsn: url.toString(), poolSize: 1);
    final role = 'install_${DateTime.now().microsecondsSinceEpoch}_${Random().nextInt(100000)}';
    final fixture = TestPostgresInstallation._(
      admin,
      await Directory.systemTemp.createTemp('postgres-installation-'),
      url,
      role,
      cleanUp,
    );
    cleanUp(() async {
      for (final name in fixture._databases.reversed) {
        await admin.execute('DROP DATABASE IF EXISTS "$name" WITH (FORCE)');
      }
      await admin.execute('DROP ROLE IF EXISTS "$role"');
      await admin.close();
      await fixture.root.delete(recursive: true);
    });
    await admin.execute(
      "CREATE ROLE \"$role\" LOGIN PASSWORD 'SyntheticInstallX9' NOSUPERUSER NOCREATEDB NOCREATEROLE",
    );
    fixture.dsn = await fixture.database('source');
    if (hybrid) {
      final installer = await PostgresBackend.open(
        dsn: url.replace(path: Uri.parse(fixture.dsn).path).toString(),
        poolSize: 1,
      );
      try {
        await installer.execute('CREATE EXTENSION IF NOT EXISTS vector WITH SCHEMA public');
      } finally {
        await installer.close();
      }
    }
    return fixture;
  }

  Future<String> database(String suffix, {String? source}) async {
    final name = '${_role}_$suffix';
    final template = source == null ? '' : ' TEMPLATE "${Uri.parse(source).pathSegments.single}"';
    await _admin.execute('CREATE DATABASE "$name" OWNER "$_role"$template');
    _databases.add(name);
    return _url.replace(userInfo: '$_role:SyntheticInstallX9', path: '/$name').toString();
  }

  Future<PostgresBackend> open({
    String? dsn,
    Directory? dataDir,
    bool initialize = false,
    bool hybrid = false,
    PostgresInterlock? writer,
  }) async {
    final backend = await PostgresBackend.open(
      dsn: dsn ?? this.dsn,
      poolSize: 1,
      writer: writer ?? PostgresInterlock(),
      onFatalLoss: fatal.complete,
      installation: PostgresInstallation(dataDir ?? root, hybrid: hybrid),
      initialize: initialize,
    );
    _cleanUp(backend.close);
    return backend;
  }

  Future<PostgresBackend> observe({String? dsn}) async {
    final observer = await PostgresBackend.open(dsn: dsn ?? this.dsn, poolSize: 1);
    _cleanUp(observer.close);
    return observer;
  }
}
