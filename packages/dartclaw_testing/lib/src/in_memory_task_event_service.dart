import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';

import 'unused_database_backend.dart';

/// In-memory task-event service for tests that do not exercise SQL.
final class InMemoryTaskEventService extends TaskEventService {
  new() : super(const UnusedDatabaseBackend('task event service'));

  final List<TaskEvent> _events = [];
  var _closed = false;

  Future<void> close() async => _closed = true;

  @override
  Future<void> insert(TaskEvent event) async {
    _ensureOpen();
    _events.add(event);
  }

  @override
  Future<List<TaskEvent>> listForTask(String taskId, {TaskEventKind? kind, int? limit}) async {
    _ensureOpen();
    final matching = _events.where((event) => event.taskId == taskId && (kind == null || event.kind == kind)).toList()
      ..sort((left, right) => left.timestamp.compareTo(right.timestamp));
    return limit == null ? matching : matching.take(limit).toList();
  }

  @override
  Future<int> countForTask(String taskId, {TaskEventKind? kind}) async =>
      (await listForTask(taskId, kind: kind)).length;

  @override
  Future<Map<String, DateTime>> firstRunningTimes(Iterable<String> taskIds) async {
    _ensureOpen();
    final ids = taskIds.toSet();
    final earliest = <String, DateTime>{};
    for (final event in _events) {
      if (event.kind != TaskEventKind.statusChanged || !ids.contains(event.taskId)) continue;
      if (event.details['newStatus'] != 'running') continue;
      final current = earliest[event.taskId];
      if (current == null || event.timestamp.isBefore(current)) earliest[event.taskId] = event.timestamp;
    }
    return earliest;
  }

  @override
  Future<List<TaskEvent>> listByKind(TaskEventKind kind, {String? detailsContaining}) async {
    _ensureOpen();
    return _events
        .where(
          (event) =>
              event.kind == kind &&
              (detailsContaining == null || jsonEncode(event.details).contains(detailsContaining)),
        )
        .toList()
      ..sort((left, right) => left.timestamp.compareTo(right.timestamp));
  }

  void _ensureOpen() {
    if (_closed) throw StateError('Task event service is closed');
  }
}
