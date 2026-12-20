import 'task.dart';
import 'task_artifact.dart';
import 'task_status.dart';

/// Storage-agnostic contract for task persistence.
abstract class TaskRepository {
  /// Applies RFC 7396 object merge semantics without changing [target].
  static Map<String, dynamic> mergeConfigJsonPatch(Map<String, dynamic> target, Map<String, dynamic> patch) {
    final merged = {...target};
    for (final entry in patch.entries) {
      final value = entry.value;
      if (value == null) {
        merged.remove(entry.key);
      } else if (value is Map) {
        final previous = merged[entry.key];
        merged[entry.key] = mergeConfigJsonPatch(
          previous is Map ? Map<String, dynamic>.from(previous) : <String, dynamic>{},
          Map<String, dynamic>.from(value),
        );
      } else {
        merged[entry.key] = value;
      }
    }
    return merged;
  }

  /// Inserts a new task.
  Future<void> insert(Task task);

  /// Returns the task with [id], or null when missing.
  Future<Task?> getById(String id);

  /// Lists tasks ordered by newest first.
  Future<List<Task>> list({TaskStatus? status});

  /// Lists tasks whose `workflowRunId` is in [runIds], ordered by newest first.
  ///
  /// Empty [runIds] returns an empty list.
  Future<List<Task>> listByWorkflowRunIds(Iterable<String> runIds);

  /// Persists an update to an existing task.
  Future<void> update(Task task);

  /// Persists transition fields and transition-safe config fields only when the
  /// current status matches [expectedStatus] and the stored version matches the task.
  ///
  /// Returns `true` when the update was applied, or `false` when the row is
  /// missing or its status or version changed before the write.
  Future<bool> updateIfStatus(Task task, {required TaskStatus expectedStatus});

  /// Writes the task and execution together if [expectedStatus] and the task version still match.
  ///
  /// Returns `true` when the update was applied, or `false` when the row is
  /// missing or its status or version changed before the write.
  Future<bool> updateMutableFieldsIfStatus(Task task, {required TaskStatus expectedStatus});

  /// Atomically merges [patch] into the task's `configJson` when the current
  /// status matches [expectedStatus].
  ///
  /// Merge semantics follow RFC 7396 JSON Merge Patch: keys in [patch] replace
  /// matching keys in `configJson`; null values remove keys. Implementations
  /// preserve concurrent updates to disjoint config keys.
  ///
  /// Returns `true` when the patch was applied, or `false` when the row is
  /// missing or its status changed before the write.
  Future<bool> mergeConfigJsonIfStatus(String taskId, Map<String, dynamic> patch, {required TaskStatus expectedStatus});

  /// Deletes a task by id.
  Future<void> delete(String id);

  /// Inserts an artifact row.
  Future<void> insertArtifact(TaskArtifact artifact);

  /// Returns the artifact with [id], or null when missing.
  Future<TaskArtifact?> getArtifactById(String id);

  /// Lists artifacts for a task ordered by oldest first.
  Future<List<TaskArtifact>> listArtifactsByTask(String taskId);

  /// Deletes an artifact by id.
  Future<void> deleteArtifact(String id);

  /// Releases underlying resources.
  Future<void> dispose();
}
