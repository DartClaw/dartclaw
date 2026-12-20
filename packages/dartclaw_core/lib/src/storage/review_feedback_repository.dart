import 'dart:convert';

import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DatabaseBackend;

import '../task/review_feedback.dart';
import 'stored_time.dart';

/// Filters a feedback listing; every set field must match, and [since] and [until] are inclusive.
final class ReviewFeedbackFilter {
  /// Creates a filter; an unset field matches every row.
  const new({
    this.projectId,
    this.taskId,
    this.runId,
    this.stepId,
    this.resolution,
    this.resolverKind,
    this.since,
    this.until,
    this.workScope,
  });

  /// Rows for this project.
  final String? projectId;

  /// Rows for this task.
  final String? taskId;

  /// Rows for this workflow run, its gates and its child tasks alike.
  final String? runId;

  /// Rows for this gate step.
  final String? stepId;

  /// Rows with this resolution.
  final ReviewFeedbackResolution? resolution;

  /// Rows whose resolver has this kind.
  final ReviewResolverKind? resolverKind;

  /// Rows created at or after this time.
  final DateTime? since;

  /// Rows created at or before this time.
  final DateTime? until;

  /// A scoped row must name only tasks and runs proven visible to the caller.
  final ({Set<String> taskIds, Set<String> runIds})? workScope;

  /// Checks the scope against [row] without projecting its contents.
  bool includesWork(ReviewFeedback row) {
    final scope = workScope;
    if (scope == null) return true;
    return (row.taskId == null || scope.taskIds.contains(row.taskId)) &&
        (row.runId == null || scope.runIds.contains(row.runId));
  }
}

/// The append-only review feedback record on the shared task backend.
///
/// Rows are never updated or deleted.
class ReviewFeedbackRepository {
  /// Creates the repository on [_backend], the backend the task and run repositories share.
  const new(this._backend);

  final DatabaseBackend _backend;

  /// Appends [feedback] as one INSERT.
  ///
  /// The INSERT runs on the backend, so inside a caller's transaction it commits or rolls back with it; this never
  /// opens a transaction of its own.
  Future<void> append(ReviewFeedback feedback) async {
    await _backend.execute(
      '''
      INSERT INTO review_feedback (id, task_id, run_id, project_id, step_id, revision, resolution, text,
        resolver_kind, resolver_id, resolver_name, surface, created_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''',
      [
        feedback.id,
        feedback.taskId,
        feedback.runId,
        feedback.projectId,
        feedback.stepId,
        feedback.revision,
        feedback.resolution.wireName,
        feedback.text,
        feedback.resolver.kind.name,
        feedback.resolver.id,
        feedback.resolver.displayName,
        feedback.resolver.surface,
        storedUtcTime(feedback.createdAt),
      ],
    );
  }

  /// Lists rows matching [filter], newest first (`createdAt`, then `id`, descending).
  Future<List<ReviewFeedback>> list(ReviewFeedbackFilter filter, {int limit = 50, int offset = 0}) async {
    final where = <String>[];
    final params = <Object?>[];
    void match(String column, Object? value) {
      if (value == null) return;
      where.add('$column = ?');
      params.add(value);
    }

    match('project_id', filter.projectId);
    match('task_id', filter.taskId);
    match('run_id', filter.runId);
    match('step_id', filter.stepId);
    match('resolution', filter.resolution?.wireName);
    match('resolver_kind', filter.resolverKind?.name);
    if (filter.workScope case final scope?) {
      where.add('(task_id IS NULL OR task_id IN (SELECT jsonb_array_elements_text(?::jsonb)))');
      where.add('(run_id IS NULL OR run_id IN (SELECT jsonb_array_elements_text(?::jsonb)))');
      params.addAll([jsonEncode(scope.taskIds.toList()), jsonEncode(scope.runIds.toList())]);
    }
    if (filter.since case final since?) {
      where.add('created_at >= ?');
      params.add(storedUtcTime(since));
    }
    if (filter.until case final until?) {
      where.add('created_at <= ?');
      params.add(storedUtcTime(until));
    }
    final rows = await _backend.query(
      '''
      SELECT id, task_id, run_id, project_id, step_id, revision, resolution, text, resolver_kind, resolver_id,
        resolver_name, surface, created_at
      FROM review_feedback
      ${where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}'}
      ORDER BY created_at DESC, id DESC
      LIMIT ? OFFSET ?
      ''',
      [...params, limit, offset],
    );
    return rows.map(_fromRow).toList(growable: false);
  }

  ReviewFeedback _fromRow(Map<String, Object?> row) => ReviewFeedback(
    id: row['id'] as String,
    taskId: row['task_id'] as String?,
    runId: row['run_id'] as String?,
    projectId: row['project_id'] as String?,
    stepId: row['step_id'] as String?,
    revision: row['revision'] as int?,
    resolution:
        ReviewFeedbackResolution.tryParse(row['resolution'] as String) ??
        (throw FormatException('Unknown review feedback resolution', row['resolution'])),
    text: row['text'] as String,
    resolver: ReviewResolver(
      kind:
          ReviewResolverKind.tryParse(row['resolver_kind'] as String) ??
          (throw FormatException('Unknown review resolver kind', row['resolver_kind'])),
      surface: row['surface'] as String,
      id: row['resolver_id'] as String?,
      displayName: row['resolver_name'] as String?,
    ),
    createdAt: DateTime.parse(row['created_at'] as String),
  );
}
