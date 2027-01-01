import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart' show TaskEvent, TaskEventKind;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DatabaseBackend;
import 'package:logging/logging.dart';

import 'file_execution_store.dart';

/// Persistence for task timeline events.
///
/// Writes complete before the returned future completes.
class TaskEventService {
  static final _log = Logger('TaskEventService');

  final DatabaseBackend? _backend;
  final FileExecutionStore? _fileStore;

  /// Creates the service against a prepared task [backend].
  new(this._backend) : _fileStore = null;

  /// Creates the service against a standalone execution checkpoint.
  new file(FileExecutionStore store) : _backend = null, _fileStore = store;

  /// Inserts a single event before the returned future completes.
  Future<void> insert(TaskEvent event) async {
    final fileStore = _fileStore;
    if (fileStore != null) {
      await fileStore.update((state) {
        final events = state['events'] as Map<String, dynamic>;
        if (events.containsKey(event.id)) throw StateError('TaskEvent already exists: ${event.id}');
        events[event.id] = event.toJson();
      });
      return;
    }
    final stmt = await _backend!.prepare(
      'INSERT INTO task_events (id, task_id, timestamp, kind, details) VALUES (?, ?, ?, ?, ?)',
    );
    try {
      await stmt.execute([
        event.id,
        event.taskId,
        event.timestamp.toIso8601String(),
        event.kind.name,
        jsonEncode(event.details),
      ]);
    } finally {
      await stmt.close();
    }
  }

  /// Retrieves events for a task in chronological order (oldest first).
  ///
  /// Optionally filtered by [kind] and limited to [limit] results.
  Future<List<TaskEvent>> listForTask(String taskId, {TaskEventKind? kind, int? limit}) async {
    final fileStore = _fileStore;
    if (fileStore != null) {
      return fileStore.read((state) {
        final events = (state['events'] as Map<String, dynamic>).values
            .map((row) => TaskEvent.fromJson(Map<String, dynamic>.from(row as Map)))
            .where((event) => event.taskId == taskId && (kind == null || event.kind == kind))
            .toList();
        events.sort((a, b) => a.timestamp.compareTo(b.timestamp));
        return limit == null ? events : events.take(limit).toList();
      });
    }
    final filter = _taskFilter(taskId, kind);
    final limitClause = limit != null ? ' LIMIT $limit' : '';

    final stmt = await _backend!.prepare(
      'SELECT id, task_id, timestamp, kind, details FROM task_events '
      'WHERE ${filter.whereClause} ORDER BY timestamp ASC$limitClause',
    );
    try {
      return (await stmt.query(filter.params)).map(_eventFromRow).toList();
    } finally {
      await stmt.close();
    }
  }

  /// Events of [kind] across every task, oldest first.
  ///
  /// [detailsContaining] keeps only events whose stored details text contains it: a prefilter, so the caller still
  /// reads the decoded details. Details that are not a JSON object decode as empty, as for every other read here.
  Future<List<TaskEvent>> listByKind(TaskEventKind kind, {String? detailsContaining}) async {
    final fileStore = _fileStore;
    if (fileStore != null) {
      return fileStore.read((state) {
        final events = (state['events'] as Map<String, dynamic>).values
            .map((row) => TaskEvent.fromJson(Map<String, dynamic>.from(row as Map)))
            .where(
              (event) =>
                  event.kind == kind &&
                  (detailsContaining == null || jsonEncode(event.details).contains(detailsContaining)),
            )
            .toList();
        events.sort((a, b) => a.timestamp.compareTo(b.timestamp));
        return events;
      });
    }
    final rows = await _backend!.query(
      'SELECT id, task_id, timestamp, kind, details FROM task_events WHERE kind = ?'
      '${detailsContaining == null ? '' : ' AND details LIKE ?'} ORDER BY timestamp ASC, id ASC',
      [kind.name, if (detailsContaining != null) '%$detailsContaining%'],
    );
    return rows.map(_eventFromRow).toList();
  }

  /// Returns the count of events for a task, optionally filtered by kind.
  Future<int> countForTask(String taskId, {TaskEventKind? kind}) async {
    final fileStore = _fileStore;
    if (fileStore != null) {
      return fileStore.read(
        (state) => (state['events'] as Map<String, dynamic>).values
            .map((row) => TaskEvent.fromJson(Map<String, dynamic>.from(row as Map)))
            .where((event) => event.taskId == taskId && (kind == null || event.kind == kind))
            .length,
      );
    }
    final filter = _taskFilter(taskId, kind);
    final stmt = await _backend!.prepare('SELECT COUNT(*) as cnt FROM task_events WHERE ${filter.whereClause}');
    try {
      final rows = await stmt.query(filter.params);
      return (rows.firstOrNull?['cnt'] as num?)?.toInt() ?? 0;
    } finally {
      await stmt.close();
    }
  }

  /// For each of [taskIds], the time of its earliest `statusChanged` event to `running`; a task that never ran has no
  /// entry.
  ///
  /// This is a task's start on the duration clock, which `Task.startedAt` is not: that resets on every push-back round.
  /// One read for the whole set.
  Future<Map<String, DateTime>> firstRunningTimes(Iterable<String> taskIds) async {
    final ids = taskIds.toSet();
    if (ids.isEmpty) return const {};
    final fileStore = _fileStore;
    final List<TaskEvent> statusEvents;
    if (fileStore != null) {
      statusEvents = await fileStore.read(
        (state) => (state['events'] as Map<String, dynamic>).values
            .map((row) => TaskEvent.fromJson(Map<String, dynamic>.from(row as Map)))
            .where((event) => event.kind == TaskEventKind.statusChanged && ids.contains(event.taskId))
            .toList(),
      );
    } else {
      final rows = await _backend!.query(
        'SELECT id, task_id, timestamp, kind, details FROM task_events '
        'WHERE kind = ? AND task_id IN (SELECT jsonb_array_elements_text(?::jsonb))',
        [TaskEventKind.statusChanged.name, jsonEncode(ids.toList())],
      );
      statusEvents = rows.map(_eventFromRow).toList();
    }
    return _earliestRunningTimes(statusEvents);
  }

  ({String whereClause, List<Object?> params}) _taskFilter(String taskId, TaskEventKind? kind) {
    final where = ['task_id = ?'];
    final params = <Object?>[taskId];
    if (kind != null) {
      where.add('kind = ?');
      params.add(kind.name);
    }
    return (whereClause: where.join(' AND '), params: params);
  }

  TaskEvent _eventFromRow(Map<String, Object?> row) {
    Map<String, dynamic> details = const {};
    final detailsJson = row['details'] as String?;
    if (detailsJson != null && detailsJson.isNotEmpty) {
      try {
        details = jsonDecode(detailsJson) as Map<String, dynamic>;
      } catch (e) {
        _log.warning('Malformed details JSON for event ${row['id']}: $e');
      }
    }
    return TaskEvent(
      id: row['id'] as String,
      taskId: row['task_id'] as String,
      timestamp: DateTime.parse(row['timestamp'] as String),
      kind: TaskEventKind.values.byName(row['kind'] as String),
      details: details,
    );
  }
}

Map<String, DateTime> _earliestRunningTimes(Iterable<TaskEvent> statusEvents) {
  final earliest = <String, DateTime>{};
  for (final event in statusEvents) {
    if (event.details['newStatus'] != 'running') continue;
    final current = earliest[event.taskId];
    if (current == null || event.timestamp.isBefore(current)) earliest[event.taskId] = event.timestamp;
  }
  return earliest;
}
