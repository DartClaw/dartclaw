import 'dart:convert';

import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DatabaseBackend;

import 'prompt_job_run.dart';
import 'stored_time.dart';

/// The prompt-job run record on the shared task backend, and the only writer of `prompt_job_runs`.
class PromptJobRunRepository {
  /// Creates the repository on [_backend], the backend the task and run repositories share.
  const new(this._backend);

  final DatabaseBackend _backend;

  static const _maxLimit = 500;
  static const _columns =
      'id, job_id, started_at, ended_at, status, session_id, error, input_tokens, output_tokens, '
      'cache_read_tokens, cache_write_tokens, details';

  /// Stores [run] as one INSERT.
  Future<void> insert(PromptJobRun run) async {
    await _backend.execute('INSERT INTO prompt_job_runs ($_columns) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)', [
      run.id,
      run.jobId,
      storedUtcTime(run.startedAt),
      ..._outcomeValues(run),
    ]);
  }

  /// Writes [run]'s end, status, session, error and token totals onto its stored record while that record is still
  /// `running`, and returns whether it did.
  ///
  /// A record already `completed` or `failed` is left unchanged and gives `false`, so a fire finishing after a later
  /// server start marked it failed does not overwrite that. Throws [ArgumentError] when [run] is itself `running`.
  Future<bool> finish(PromptJobRun run) async {
    if (run.status == PromptJobRunStatus.running) {
      throw ArgumentError.value(run.status, 'run.status', 'A finished run must be completed or failed');
    }
    final changed = await _backend.execute(
      '''
      UPDATE prompt_job_runs
      SET ended_at = ?, status = ?, session_id = ?, error = ?, input_tokens = ?, output_tokens = ?,
        cache_read_tokens = ?, cache_write_tokens = ?, details = ?
      WHERE id = ? AND status = ?
      ''',
      [..._outcomeValues(run), run.id, PromptJobRunStatus.running.name],
    );
    return changed > 0;
  }

  /// Marks every `running` record `failed` with [error], leaving its end time unset, and returns how many it marked.
  ///
  /// Safe only while one server owns the database: call it at serve start, before the scheduler fires.
  Future<int> failInterrupted({required String error}) => _backend.execute(
    'UPDATE prompt_job_runs SET status = ?, error = ? WHERE status = ?',
    [PromptJobRunStatus.failed.name, error, PromptJobRunStatus.running.name],
  );

  /// The record with [id], or `null` when none exists.
  Future<PromptJobRun?> getById(String id) async {
    final rows = await _backend.query('SELECT $_columns FROM prompt_job_runs WHERE id = ?', [id]);
    return rows.isEmpty ? null : _fromRow(rows.single);
  }

  /// Lists records matching [filter], newest first (`startedAt`, then `id`, descending); [limit] is capped at 500.
  Future<List<PromptJobRun>> list(PromptJobRunFilter filter, {int limit = 50, int offset = 0}) async {
    final where = _where(filter);
    final rows = await _backend.query(
      '''
      SELECT $_columns
      FROM prompt_job_runs
      ${where.clause}
      ORDER BY started_at DESC, id DESC
      LIMIT ? OFFSET ?
      ''',
      [...where.params, limit > _maxLimit ? _maxLimit : limit, offset],
    );
    return rows.map(_fromRow).toList(growable: false);
  }

  /// The number of records matching [filter]: what [list] would return without a limit.
  Future<int> count(PromptJobRunFilter filter) async {
    final where = _where(filter);
    final rows = await _backend.query('SELECT COUNT(*) AS cnt FROM prompt_job_runs ${where.clause}', where.params);
    return (rows.single['cnt'] as num).toInt();
  }

  /// The number of records on each of [sessionIds], whatever their status or start; an id no record carries has no
  /// entry. One read for the whole set.
  Future<Map<String, int>> countBySession(Iterable<String> sessionIds) async {
    final ids = sessionIds.toSet();
    if (ids.isEmpty) return const {};
    final rows = await _backend.query(
      'SELECT session_id, COUNT(*) AS cnt FROM prompt_job_runs '
      'WHERE session_id IN (${List.filled(ids.length, '?').join(', ')}) GROUP BY session_id',
      [...ids],
    );
    return {for (final row in rows) row['session_id'] as String: (row['cnt'] as num).toInt()};
  }

  ({String clause, List<Object?> params}) _where(PromptJobRunFilter filter) {
    final where = <String>[];
    final params = <Object?>[];
    if (filter.jobId case final jobId?) {
      where.add('job_id = ?');
      params.add(jobId);
    }
    if (filter.status case final status?) {
      where.add('status = ?');
      params.add(status.name);
    }
    if (filter.since case final since?) {
      where.add('started_at >= ?');
      params.add(storedUtcTime(since));
    }
    if (filter.until case final until?) {
      where.add('started_at <= ?');
      params.add(storedUtcTime(until));
    }
    return (clause: where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}', params: params);
  }

  PromptJobRun _fromRow(Map<String, Object?> row) => PromptJobRun(
    id: row['id'] as String,
    jobId: row['job_id'] as String,
    startedAt: DateTime.parse(row['started_at'] as String),
    endedAt: switch (row['ended_at']) {
      final String endedAt => DateTime.parse(endedAt),
      _ => null,
    },
    status:
        PromptJobRunStatus.tryParse(row['status'] as String) ??
        (throw FormatException('Unknown prompt-job run status', row['status'])),
    sessionId: row['session_id'] as String?,
    error: row['error'] as String?,
    inputTokens: row['input_tokens'] as int,
    outputTokens: row['output_tokens'] as int,
    cacheReadTokens: row['cache_read_tokens'] as int,
    cacheWriteTokens: row['cache_write_tokens'] as int,
    details: switch (row['details']) {
      final String details => PromptJobRunDetails.fromJson(jsonDecode(details) as Map<String, Object?>),
      _ => null,
    },
  );
}

List<Object?> _outcomeValues(PromptJobRun run) => [
  run.endedAt == null ? null : storedUtcTime(run.endedAt!),
  run.status.name,
  run.sessionId,
  run.error,
  run.inputTokens,
  run.outputTokens,
  run.cacheReadTokens,
  run.cacheWriteTokens,
  run.details == null ? null : jsonEncode(run.details!.toJson()),
];
