import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart' show ChannelClaims, RepeatedIngress, RunOrigin, WebhookDeliveryStore;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import '../workflow/workflow_run.dart' show WorkflowExecutionCursor, WorkflowRun, WorkflowWorktreeBinding;
import '../workflow/workflow_run_repository.dart' show WorkflowRunRepository, WorkflowRunSummary, WorkflowSummaryFields;
import 'workflow_effects.dart';

const _summaryColumns = 'summary_project,approval_step,step_count,token_usage_complete';

/// Database-backed repository for workflow run persistence.
///
/// Requires a prepared tasks store shared with the other task and execution repositories.
class DatabaseWorkflowRunRepository implements WorkflowRunRepository {
  final DatabaseBackend _backend;

  /// Creates the repository against a prepared [backend].
  new(this._backend);

  /// The delivery check and run creation must read the same installation.
  ChannelClaims get webhookAdmissions => ChannelClaims(_backend);

  late final WorkflowEffects effects = WorkflowEffects(_backend);

  @override
  Future<void> insert(WorkflowRun run) async {
    if (run.origin.surface == 'github' && run.origin.requestId != null) {
      return _backend.transaction((tx) async {
        await WebhookDeliveryStore.commitRun(ChannelClaims(tx), run.origin.requestId!, run.id);
        // A distinct delivery can arrive after the host's active-PR check and before admission.
        final inputs = run.variablesJson;
        if (inputs['PR_NUMBER'] case final number?) {
          for (final existing in await list(definitionName: run.definitionName)) {
            if (!existing.status.terminal &&
                WebhookDeliveryStore.sameReview(
                  existing.variablesJson,
                  number,
                  projectId: inputs['PROJECT'],
                  repo: inputs['REPO'] ?? '',
                )) {
              throw const RepeatedIngress();
            }
          }
        }
        await _insert(run);
      });
    }
    await _insert(run);
  }

  Future<void> _insert(WorkflowRun run) async {
    final stmt = await _backend.prepare('''
      INSERT INTO workflow_runs (
        id, definition_name, status, context_json, variables_json,
        started_at, updated_at, completed_at, error_message,
        total_tokens, current_step_index, definition_json,
        execution_cursor_json, workflow_worktree_json, origin_json, $_summaryColumns
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ''');
    try {
      await stmt.execute([
        run.id,
        run.definitionName,
        run.status.name,
        _encodeJson(run.contextJson),
        _encodeJson(run.variablesJson),
        run.startedAt.toIso8601String(),
        run.updatedAt.toIso8601String(),
        run.completedAt?.toIso8601String(),
        run.errorMessage,
        run.totalTokens,
        run.currentStepIndex,
        _encodeJson(run.definitionJson),
        _encodeJsonNullable(run.executionCursor?.toJson()),
        _encodeWorkflowWorktreeBindings(run.workflowWorktrees),
        _encodeJson(run.origin.toJson()),
        ..._summaryFields(run),
      ]);
    } finally {
      await stmt.close();
    }
  }

  @override
  Future<WorkflowRun?> getById(String id) async {
    final stmt = await _backend.prepare('SELECT * FROM workflow_runs WHERE id = ?');
    try {
      final rows = await stmt.query([id]);
      return rows.isEmpty ? null : _workflowRunFromRow(rows.first);
    } finally {
      await stmt.close();
    }
  }

  @override
  Future<List<WorkflowRun>> list({WorkflowRunStatus? status, String? definitionName}) async => (await _list(
    '*',
    status: status,
    definitionName: definitionName,
  )).map(_workflowRunFromRow).toList(growable: false);

  /// Returns only display fields. The install's stable tie-breaker also serves the all-runs view.
  Future<List<WorkflowRunSummary>> summaries({
    WorkflowRunStatus? status,
    String? definitionName,
    int? limit,
    int offset = 0,
  }) async {
    const fields =
        'id,definition_name,status,started_at,updated_at,completed_at,total_tokens,current_step_index,origin_json,'
        '$_summaryColumns';
    final rows = await _list(fields, status: status, definitionName: definitionName, limit: limit, offset: offset);
    return [
      for (final row in rows)
        (
          id: row['id'] as String,
          definitionName: row['definition_name'] as String,
          status: WorkflowRunStatus.values.byName(row['status'] as String),
          startedAt: DateTime.parse(row['started_at'] as String),
          updatedAt: DateTime.parse(row['updated_at'] as String),
          completedAt: _decodeDateTime(row['completed_at']),
          totalTokens: row['total_tokens'] as int,
          tokenUsageComplete: row['token_usage_complete'] == 1,
          currentStepIndex: row['current_step_index'] as int,
          origin: RunOrigin.fromJson(_decodeJsonNullable(row['origin_json'])),
          projectId: row['summary_project'] as String?,
          approvalStepId: row['approval_step'] as String?,
          stepCount: row['step_count'] as int?,
        ),
    ];
  }

  List<Object?> _summaryFields(WorkflowRun run) {
    final summary = run.summary;
    return [summary.projectId, summary.approvalStepId, summary.stepCount, summary.tokenUsageComplete];
  }

  Future<List<Map<String, Object?>>> _list(
    String columns, {
    WorkflowRunStatus? status,
    String? definitionName,
    int? limit,
    int offset = 0,
  }) async {
    final where = <String>[];
    final params = <Object?>[];
    if (status != null) {
      where.add('status = ?');
      params.add(status.name);
    }
    if (definitionName != null) {
      where.add('definition_name = ?');
      params.add(definitionName);
    }
    final buffer = StringBuffer('SELECT $columns FROM workflow_runs');
    if (where.isNotEmpty) {
      buffer.write(' WHERE ${where.join(' AND ')}');
    }
    buffer.write(' ORDER BY started_at DESC, id DESC');
    if (limit != null) {
      buffer.write(' LIMIT ? OFFSET ?');
      params.addAll([limit, offset]);
    }

    return _backend.query(buffer.toString(), params);
  }

  @override
  Future<bool> update(WorkflowRun run, {WorkflowRunStatus? expectedStatus, DateTime? expectedUpdatedAt}) async {
    final stmt = await _backend.prepare('''
      UPDATE workflow_runs
      SET
        status = ?,
        context_json = ?,
        variables_json = ?,
        updated_at = ?,
        completed_at = ?,
        error_message = ?,
        total_tokens = ?,
        current_step_index = ?,
        definition_json = ?,
        execution_cursor_json = ?, summary_project = ?, approval_step = ?, step_count = ?, token_usage_complete = ?
      WHERE id = ?${expectedStatus == null ? '' : ' AND status = ?'}${expectedUpdatedAt == null ? '' : ' AND updated_at = ?'}
    ''');
    try {
      final changed = await stmt.execute([
        run.status.name,
        _encodeJson(run.contextJson),
        _encodeJson(run.variablesJson),
        run.updatedAt.toIso8601String(),
        run.completedAt?.toIso8601String(),
        run.errorMessage,
        run.totalTokens,
        run.currentStepIndex,
        _encodeJson(run.definitionJson),
        _encodeJsonNullable(run.executionCursor?.toJson()),
        ..._summaryFields(run),
        run.id,
        if (expectedStatus != null) expectedStatus.name,
        if (expectedUpdatedAt != null) expectedUpdatedAt.toIso8601String(),
      ]);
      return changed > 0;
    } finally {
      await stmt.close();
    }
  }

  @override
  Future<WorkflowRun?> transitionStatus(
    String id, {
    required WorkflowRunStatus expectedStatus,
    required WorkflowRunStatus status,
    DateTime? completedAt,
  }) async {
    final statement = await _backend.prepare('''
      UPDATE workflow_runs SET status = ?, updated_at = ?, completed_at = ?, error_message = NULL
      WHERE id = ? AND status = ? RETURNING *
    ''');
    try {
      final rows = await statement.query([
        status.name,
        DateTime.now().toIso8601String(),
        completedAt?.toIso8601String(),
        id,
        expectedStatus.name,
      ]);
      return rows.isEmpty ? null : _workflowRunFromRow(rows.single);
    } finally {
      await statement.close();
    }
  }

  @override
  Future<void> delete(String id) async {
    final stmt = await _backend.prepare('DELETE FROM workflow_runs WHERE id = ?');
    try {
      await stmt.execute([id]);
    } finally {
      await stmt.close();
    }
  }

  @override
  Future<void> setWorktreeBinding(String runId, WorkflowWorktreeBinding binding) => _backend.transaction((tx) async {
    final rows = await tx.query('SELECT workflow_worktree_json FROM workflow_runs WHERE id = ? FOR UPDATE', [runId]);
    if (rows.isEmpty) throw ArgumentError('Workflow run not found: $runId');
    final existing = _decodeWorkflowWorktreeBindings(rows.single['workflow_worktree_json']);
    await tx.execute('UPDATE workflow_runs SET workflow_worktree_json = ?, updated_at = ? WHERE id = ?', [
      _encodeWorkflowWorktreeBindings([
        for (final candidate in existing)
          if (candidate.key != binding.key) candidate,
        binding,
      ]),
      DateTime.now().toIso8601String(),
      runId,
    ]);
  });

  @override
  Future<WorkflowWorktreeBinding?> getWorktreeBinding(String runId) async {
    final bindings = await getWorktreeBindings(runId);
    return bindings.isEmpty ? null : bindings.last;
  }

  @override
  Future<List<WorkflowWorktreeBinding>> getWorktreeBindings(String runId) async {
    final stmt = await _backend.prepare('SELECT workflow_worktree_json FROM workflow_runs WHERE id = ?');
    try {
      final rows = await stmt.query([runId]);
      if (rows.isEmpty) return const [];
      return _decodeWorkflowWorktreeBindings(rows.first['workflow_worktree_json']);
    } finally {
      await stmt.close();
    }
  }

  WorkflowRun _workflowRunFromRow(Map<String, Object?> row) {
    return WorkflowRun(
      id: row['id'] as String,
      definitionName: row['definition_name'] as String,
      status: WorkflowRunStatus.values.byName(row['status'] as String),
      contextJson: _decodeJson(row['context_json'] as String),
      variablesJson: _decodeStringMap(row['variables_json'] as String),
      startedAt: DateTime.parse(row['started_at'] as String),
      updatedAt: DateTime.parse(row['updated_at'] as String),
      completedAt: _decodeDateTime(row['completed_at']),
      errorMessage: row['error_message'] as String?,
      totalTokens: (row['total_tokens'] as int?) ?? 0,
      tokenUsageComplete: row['token_usage_complete'] == 1,
      currentStepIndex: (row['current_step_index'] as int?) ?? 0,
      definitionJson: _decodeJson(row['definition_json'] as String),
      executionCursor: _decodeExecutionCursor(row['execution_cursor_json']),
      workflowWorktrees: _decodeWorkflowWorktreeBindings(row['workflow_worktree_json']),
      origin: RunOrigin.fromJson(_decodeJsonNullable(row['origin_json'])),
    );
  }

  DateTime? _decodeDateTime(Object? value) => value == null ? null : DateTime.parse(value as String);

  String _encodeJson(Map<dynamic, dynamic> value) => jsonEncode(value);

  String? _encodeJsonNullable(Map<dynamic, dynamic>? value) => value == null ? null : jsonEncode(value);

  Map<String, dynamic> _decodeJson(String value) => Map<String, dynamic>.from(jsonDecode(value) as Map);

  Map<String, dynamic>? _decodeJsonNullable(Object? value) =>
      value == null ? null : Map<String, dynamic>.from(jsonDecode(value as String) as Map);

  WorkflowExecutionCursor? _decodeExecutionCursor(Object? value) {
    final json = _decodeJsonNullable(value);
    return json == null ? null : WorkflowExecutionCursor.fromJson(json);
  }

  String? _encodeWorkflowWorktreeBindings(List<WorkflowWorktreeBinding> bindings) =>
      bindings.isEmpty ? null : jsonEncode({'items': bindings.map((binding) => binding.toJson()).toList()});

  List<WorkflowWorktreeBinding> _decodeWorkflowWorktreeBindings(Object? value) {
    final json = _decodeJsonNullable(value);
    if (json == null) return const [];
    return (json['items'] as List)
        .map((item) => WorkflowWorktreeBinding.fromJson(Map<String, dynamic>.from(item as Map)))
        .toList(growable: false);
  }

  Map<String, String> _decodeStringMap(String value) => Map<String, String>.from(jsonDecode(value) as Map);
}
