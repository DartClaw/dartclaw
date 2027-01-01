import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DatabaseBackend;
import 'package:logging/logging.dart';

import '../concurrency/repo_lock.dart';
import '../storage/atomic_write.dart';

/// The thread of `workflow.chat_notifications` that holds one workflow run's posts.
///
/// [threadId] is the identity the channel's declared capability reads from an inbound message in the thread
/// (e.g. `'spaces/AAAA/threads/CCCC'`).
class const RunThreadBinding({
  /// The channel type name (e.g. `'googlechat'`).
  required final String channelType,
  required final String threadId,
  required final String runId,
}) {
  static String _keyOf(String channelType, String threadId) => '$channelType::$threadId';

  String get _key => _keyOf(channelType, threadId);

  Map<String, dynamic> _toJson() => {'channelType': channelType, 'threadId': threadId, 'runId': runId};

  /// Reads a stored row, or returns `null` for a retired task binding, which names a `taskId` and no `runId`.
  static RunThreadBinding? _fromJson(Map<String, dynamic> json) => json['runId'] == null
      ? null
      : RunThreadBinding(
          channelType: json['channelType'] as String,
          threadId: json['threadId'] as String,
          runId: json['runId'] as String,
        );
}

/// Persisted store for [RunThreadBinding] records.
///
/// The active writer publishes its lookup view only after commit.
class RunThreadBindingStore {
  new(File file) : _file = file, _db = null;
  new postgres(DatabaseBackend db) : _db = db, _file = null;
  final DatabaseBackend? _db;
  final File? _file;
  String get _lockKey => _file?.path ?? 'thread-bindings';
  static final _log = Logger('RunThreadBindingStore');

  final _lock = RepoLock();
  var _bindings = <String, RunThreadBinding>{};

  /// Ended runs are retired by [retainRuns], after the channels register.
  /// A missing or malformed standalone file starts empty.
  Future<void> load() => _lock.acquire(_lockKey, () async {
    if (_db case final db?) {
      _bindings = await _read(db);
      return;
    }
    final file = _file!;
    _bindings = {};
    if (!file.existsSync()) {
      _log.fine('Thread bindings file not found — starting empty');
      return;
    }

    try {
      final content = await file.readAsString();
      final decoded = jsonDecode(content);
      if (decoded is! List) {
        _log.warning('Thread bindings file is not a JSON array — starting empty');
        return;
      }
      for (final entry in decoded) {
        if (entry is! Map<String, dynamic>) continue;
        try {
          if (RunThreadBinding._fromJson(entry) case final binding?) _bindings[binding._key] = binding;
        } catch (e) {
          _log.warning('Skipping malformed thread binding entry: $e');
        }
      }
      _log.fine('Loaded ${_bindings.length} thread binding(s)');
    } on FormatException catch (e) {
      _log.warning('Thread bindings file contains invalid JSON — starting empty: $e');
    } on Exception catch (e) {
      _log.warning('Failed to load thread bindings — starting empty: $e');
    }
  });

  /// Creates or overwrites a binding. Persists immediately.
  Future<void> create(RunThreadBinding binding) => _mutate((next) => next[binding._key] = binding);

  /// Returns the binding for [channelType] + [threadId], or `null`.
  RunThreadBinding? lookupByThread(String channelType, String threadId) =>
      _bindings[RunThreadBinding._keyOf(channelType, threadId)];

  /// Returns every binding of [runId].
  List<RunThreadBinding> lookupByRun(String runId) =>
      _bindings.values.where((binding) => binding.runId == runId).toList(growable: false);

  /// Removes every binding of [runId]. Persists before returning.
  Future<void> deleteByRun(String runId) => _mutate((next) => next.removeWhere((_, binding) => binding.runId == runId));

  /// Removes the bindings of every run outside [activeRunIds] and returns how many went.
  Future<int> retainRuns(Set<String> activeRunIds) => _mutate((next) {
    final before = next.length;
    next.removeWhere((_, binding) => !activeRunIds.contains(binding.runId));
    return before - next.length;
  });

  Future<Map<String, RunThreadBinding>> _read(DatabaseBackend db) async => {
    for (final row in await db.query('SELECT id,binding FROM thread_bindings'))
      row['id']! as String: ?RunThreadBinding._fromJson(jsonDecode(row['binding']! as String) as Map<String, dynamic>),
  };

  Future<T> _mutate<T>(T Function(Map<String, RunThreadBinding>) change) => _lock.acquire(_lockKey, () async {
    if (_db case final db?) {
      final (result, snapshot) = await db.transaction((tx) async {
        final before = await _read(tx);
        final next = {...before};
        final result = change(next);
        for (final key in before.keys.where((key) => !next.containsKey(key))) {
          await tx.execute('DELETE FROM thread_bindings WHERE id=?', [key]);
        }
        for (final MapEntry(:key, :value) in next.entries) {
          if (value != before[key]) {
            await tx.execute(
              'INSERT INTO thread_bindings(id,binding) VALUES (?,?) ON CONFLICT(id) DO UPDATE SET binding=excluded.binding',
              [key, jsonEncode(value._toJson())],
            );
          }
        }
        return (result, next);
      });
      _bindings = snapshot;
      return result;
    }
    final next = {..._bindings};
    final result = change(next);
    if (next.length != _bindings.length || next.keys.any((key) => next[key] != _bindings[key])) {
      await atomicWriteJson(_file!, next.values.map((binding) => binding._toJson()).toList());
      _bindings = next;
    }
    return result;
  });
}
