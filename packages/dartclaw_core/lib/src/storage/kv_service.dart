import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DatabaseBackend;

import 'atomic_write.dart';
import 'write_op.dart';

/// Hosted keys follow the installation's writer. Standalone keys stay in the private checkpoint directory.
class KvService {
  final String? _filePath;
  String get filePath => _filePath ?? (throw StateError('Hosted KV has no file'));
  final DatabaseBackend? backend;
  Map<String, dynamic>? _cache;
  final BoundedWriteQueue? _queue;

  new({required String filePath}) : _filePath = filePath, backend = null, _queue = BoundedWriteQueue();

  new postgres(DatabaseBackend writer) : backend = writer, _filePath = null, _queue = null;

  Future<String?> get(String key) async {
    if (backend case final db?) {
      final rows = await db.query('SELECT value FROM server_kv WHERE key = ?', [key]);
      return rows.firstOrNull?['value'] as String?;
    }
    final map = await _ensureCache();
    final entry = map[key] as Map<String, dynamic>?;
    return entry?['value'] as String?;
  }

  /// Returns the stored entries among [keys], in one read.
  Future<Map<String, String>> getAll(Iterable<String> keys) async {
    if (backend case final db?) {
      final rows = await db.query(
        'SELECT key, value FROM server_kv WHERE key IN (SELECT jsonb_array_elements_text(?::jsonb))',
        [jsonEncode(keys.toList())],
      );
      return {for (final row in rows) row['key']! as String: row['value']! as String};
    }
    return {for (final key in keys) key: ?await get(key)};
  }

  Future<void> set(String key, String value) {
    if (backend case final db?) {
      return db
          .execute(
            'INSERT INTO server_kv (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value',
            [key, value],
          )
          .then<void>((_) {});
    }
    final op = WriteOp(() async {
      final file = File(filePath);
      final nextMap = Map<String, dynamic>.from(await _ensureCache());
      nextMap[key] = {'value': value, 'updatedAt': DateTime.now().toIso8601String()};
      await _persist(file, nextMap);
    });
    _queue!.add(op);
    return op.completer.future;
  }

  /// Returns all entries whose key starts with [prefix].
  Future<Map<String, String>> getByPrefix(String prefix) async {
    if (backend case final db?) {
      final rows = await db.query('SELECT key, value FROM server_kv WHERE starts_with(key, ?)', [prefix]);
      return {for (final row in rows) row['key']! as String: row['value']! as String};
    }
    final map = await _ensureCache();
    final result = <String, String>{};
    for (final entry in map.entries) {
      if (entry.key.startsWith(prefix)) {
        final value = (entry.value as Map<String, dynamic>)['value'] as String?;
        if (value != null) result[entry.key] = value;
      }
    }
    return result;
  }

  Future<void> delete(String key) {
    if (backend case final db?) return db.execute('DELETE FROM server_kv WHERE key = ?', [key]).then<void>((_) {});
    final op = WriteOp(() async {
      final file = File(filePath);
      if (!file.existsSync() && (_cache == null || _cache!.isEmpty)) return;

      final nextMap = Map<String, dynamic>.from(await _ensureCache());
      nextMap.remove(key);
      await _persist(file, nextMap);
    });
    _queue!.add(op);
    return op.completer.future;
  }

  Future<void> dispose() async {
    await _queue?.close();
  }

  Future<void> _persist(File file, Map<String, dynamic> nextMap) async {
    final dir = file.parent;
    if (!dir.existsSync()) await dir.create(recursive: true);
    try {
      await atomicWriteJson(file, nextMap);
      _cache = nextMap;
    } catch (e, st) {
      _cache = null;
      Error.throwWithStackTrace(e, st);
    }
  }

  Future<Map<String, dynamic>> _ensureCache() async {
    final cache = _cache;
    if (cache != null) return cache;

    final file = File(filePath);
    if (!file.existsSync()) {
      final empty = <String, dynamic>{};
      _cache = empty;
      return empty;
    }

    final loaded = Map<String, dynamic>.from(jsonDecode(await file.readAsString()) as Map<String, dynamic>);
    _cache = loaded;
    return loaded;
  }
}
