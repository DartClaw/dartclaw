import 'package:dartclaw_kernel/dartclaw_kernel.dart';

/// The backend an in-memory double hands its SQL-backed superclass; any SQL call throws.
final class UnusedDatabaseBackend implements DatabaseBackend {
  const new(this._owner);

  /// Names the double in the error, so a call it does not override says which one leaked to SQL.
  final String _owner;

  @override
  Future<void> close() async {}

  @override
  Future<int> execute(String sql, [List<Object?> parameters = const []]) => _unsupported();

  @override
  Future<DatabaseStatement> prepare(String sql) => _unsupported();

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> parameters = const []]) => _unsupported();

  @override
  Future<T> transaction<T>(Future<T> Function(DatabaseBackend tx) body) => body(this);

  Never _unsupported() => throw UnsupportedError('The in-memory $_owner does not use SQL');
}
