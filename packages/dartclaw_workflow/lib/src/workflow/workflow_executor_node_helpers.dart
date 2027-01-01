part of 'workflow_executor.dart';

extension WorkflowExecutorNodeHelpers on WorkflowExecutor {
  // ── Parallel group + graph node helpers ────────────────────────────────────

  int _nodeIndexForStepIndex(List<WorkflowNode> nodes, Map<String, int> stepIndexById, int stepIndex) {
    if (nodes.isEmpty) return 0;
    for (var index = 0; index < nodes.length; index++) {
      final referencedIndexes = _referencedStepIdsForNode(nodes[index])
          .map((stepId) => stepIndexById[stepId])
          .nonNulls
          .toList(growable: false);
      if (referencedIndexes.contains(stepIndex)) {
        return index;
      }
      final firstStepIndex = referencedIndexes.isEmpty
          ? 0
          : referencedIndexes.reduce((left, right) => left < right ? left : right);
      if (firstStepIndex >= stepIndex) {
        return index;
      }
    }
    return nodes.length;
  }

  int _nodeIndexForCursor(List<WorkflowNode> nodes, Map<String, int> stepIndexById, WorkflowExecutionCursor cursor) =>
      _nodeIndexForStepIndex(nodes, stepIndexById, cursor.stepIndex);

  int _firstStepIndexForNode(WorkflowNode node, Map<String, int> stepIndexById) {
    final indexes = _referencedStepIdsForNode(node)
        .map((stepId) => stepIndexById[stepId])
        .nonNulls
        .toList(growable: false);
    if (indexes.isEmpty) return 0;
    return indexes.reduce((left, right) => left < right ? left : right);
  }

  Iterable<String> _referencedStepIdsForNode(WorkflowNode node) sync* {
    switch (node) {
      case ActionNode(stepId: final stepId):
        yield stepId;
      case ParallelGroupNode(stepIds: final stepIds):
        yield* stepIds;
      case LoopNode(stepIds: final stepIds):
        yield* stepIds;
      case ForeachNode(stepId: final stepId, childStepIds: final childStepIds):
        yield stepId;
        yield* childStepIds;
    }
  }

  // ── Step promotion (non-foreach) ────────────────────────────────────────────

  Future<WorkflowFailure?> _promoteWorkflowTask({
    required WorkflowRun run,
    required WorkflowStep step,
    required Task task,
    required WorkflowContext context,
    required Map<String, dynamic> outputs,
    required String? projectId,
    required String promotionStrategy,
  }) async {
    if (promotionStrategy == 'none') {
      return null;
    }

    final promote = _turnAdapter?.promoteWorkflowBranch;
    if (promote == null) {
      outputs['${step.id}.promotion'] = 'failed';
      return const WorkflowPromotionFailure('promotion failed: host promotion callback is not configured');
    }

    final promotionProjectId = projectId?.trim();
    if (promotionProjectId == null || promotionProjectId.isEmpty) {
      outputs['${step.id}.promotion'] = 'failed';
      return const WorkflowPromotionFailure('promotion failed: step has no project binding');
    }

    if (task.worktreeJson == null) {
      // No worktree was bound to this task — nothing to promote.
      return null;
    }
    final branch = (task.worktreeJson?['branch'] as String?)?.trim();
    if (branch == null || branch.isEmpty) {
      outputs['${step.id}.promotion'] = 'failed';
      return const WorkflowPromotionFailure('promotion failed: task worktree branch is unavailable');
    }

    final integrationBranch = (context['_workflow.git.integration_branch'] as String?)?.trim();
    if (integrationBranch == null || integrationBranch.isEmpty) {
      outputs['${step.id}.promotion'] = 'failed';
      return const WorkflowPromotionFailure('promotion failed: integration branch is not initialized');
    }

    final promotionResult = await _repository.promoteGit(
      run,
      'step:${task.id}',
      promotionProjectId,
      branch,
      integrationBranch,
      promotionStrategy,
      () => promote(
        runId: run.id,
        projectId: promotionProjectId,
        branch: branch,
        integrationBranch: integrationBranch,
        strategy: promotionStrategy,
      ),
    );

    switch (promotionResult) {
      case final WorkflowGitPromotionHeld hold:
        context.executionSurfaceHold ??= WorkflowExecutionSurfaceHold.fromPromotion(branch, hold);
        outputs['${step.id}.promotion'] = 'held';
        outputs['${step.id}.promotion.taskId'] = task.id;
        return null;
      case WorkflowGitPromotionSuccess(:final commitSha):
        outputs['${step.id}.promotion'] = 'success';
        outputs['${step.id}.promotion_sha'] = commitSha;
        return null;
      case WorkflowGitPromotionConflict(:final conflictingFiles, :final details):
        outputs['${step.id}.promotion'] = 'conflict';
        outputs['${step.id}.promotion_details'] = details;
        final summary = conflictingFiles.isEmpty ? 'merge conflict' : conflictingFiles.join(', ');
        return WorkflowPromotionConflictFailure('promotion-conflict: $summary');
      case WorkflowGitPromotionError(:final message):
        outputs['${step.id}.promotion'] = 'failed';
        return WorkflowPromotionFailure('promotion failed: $message');
      case WorkflowGitPromotionSerializeRemaining():
        // Used for non-foreach promotion; serialize-remaining is unreachable here.
        outputs['${step.id}.promotion'] = 'failed';
        return const WorkflowPromotionFailure('promotion failed: unexpected serialize-remaining sentinel');
    }
  }
}
