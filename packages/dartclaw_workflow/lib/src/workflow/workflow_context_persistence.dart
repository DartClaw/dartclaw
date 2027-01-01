import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show atomicWriteJson;

import '../storage/database_workflow_run_repository.dart';
import '../storage/workflow_effects.dart';
import 'workflow_context.dart';
import 'workflow_run_repository.dart';
import 'workflow_run_paths.dart';

extension WorkflowCheckpointOwnership on WorkflowRunRepository {
  /// Whether recovery requires the repository's checkpoint and its recorded worktrees.
  bool get ownsContext => effects != null;
}

extension CheckpointAuthority on WorkflowRunRepository {
  WorkflowEffects? get effects => switch (this) {
    DatabaseWorkflowRunRepository(:final effects) => effects,
    _ => null,
  };

  Future<Map<String, dynamic>> dispatch(
    String runId,
    String slot,
    List<Object?> target,
    Future<Map<String, dynamic>> Function(String? operationId) send,
  ) => effects?.dispatch(runId, slot, target, send) ?? send(null);

  Future<void> persistWorkflowContext({
    required String dataDir,
    required String runId,
    required WorkflowContext context,
  }) async {
    if (ownsContext) return;
    final file = File(workflowRunContextJson(dataDir: dataDir, runId: runId));
    await file.parent.create(recursive: true);
    await atomicWriteJson(file, context.toJson());
  }
}
