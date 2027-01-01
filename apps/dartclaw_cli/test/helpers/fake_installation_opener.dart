import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show InstallationOpener;
import 'package:postgres/postgres.dart' as pg;

/// Stands in for the server database: every inspection yields [report], or fails with [error].
final class FakeInstallationOpener implements InstallationOpener {
  new({this.report, this.error});

  final Object? report;
  final StorageException? error;
  final initializations = <bool>[];
  var inspections = 0;
  void Function(StorageException)? onFatalLoss;

  @override
  Future<PostgresBackend> call(
    DartclawConfig config, {
    GuardAuditLogger? auditLogger,
    bool initialize = false,
    void Function(StorageException)? onFatalLoss,
  }) async {
    initializations.add(initialize);
    this.onFatalLoss = onFatalLoss;
    if (error case final error?) throw error;
    return PostgresBackend.forTesting(
      pool: _ClosingPool(),
      connectionPosture: PostgresConnectionPosture(
        endpoint: pg.Endpoint(host: 'fixture.invalid', database: 'fixture'),
        sslMode: pg.SslMode.verifyFull,
        databaseIdentity: 'fixture',
        credentialRef: 'fixture',
      ),
    );
  }

  @override
  Future<T> inspect<T>(DartclawConfig config, Future<T> Function(DatabaseBackend) read) async {
    inspections++;
    if (error case final error?) throw error;
    return report as T;
  }

  @override
  Future<void> checkManualSetup(DartclawConfig config) async {
    if (error case final error?) throw error;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _ClosingPool implements pg.Pool<void> {
  @override
  Future<void> close({bool force = false}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
