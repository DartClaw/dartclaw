import 'workflow_context_persistence.dart';
import 'workflow_effect_result.dart';
import 'workflow_execution_surface_hold.dart';
import 'workflow_run.dart';
import 'workflow_run_repository.dart';
import 'workflow_turn_adapter.dart';

extension GitEffects on WorkflowRunRepository {
  Future<void> cleanupGit(
    WorkflowRun run,
    String projectId,
    bool preserveWorktrees,
    Future<void> Function({
      required String runId,
      required String projectId,
      required String status,
      required bool preserveWorktrees,
    })
    cleanup,
  ) async {
    await effects?.requireSettled(run.id);
    await dispatch(run.id, 'cleanup:${run.status.name}', [projectId, preserveWorktrees], (_) async {
      await cleanup(runId: run.id, projectId: projectId, status: run.status.name, preserveWorktrees: preserveWorktrees);
      return {};
    });
  }

  /// A held promotion can be retried only against the newly authorized candidate.
  Future<WorkflowGitPromotionResult> promoteGit(
    WorkflowRun run,
    String slot,
    String projectId,
    String branch,
    String integrationBranch,
    String strategy,
    Future<WorkflowGitPromotionResult> Function() send,
  ) async {
    if (effects == null) return send();
    final candidate = workflowApprovedCandidate((await getById(run.id))!.contextJson);
    final saved = await dispatch(
      run.id,
      'promote:$slot:$candidate',
      [projectId, branch, integrationBranch, strategy, candidate],
      (_) async {
        return switch (await send()) {
          WorkflowGitPromotionSuccess(:final commitSha) => {'commit': commitSha},
          WorkflowGitPromotionHeld(
            :final paths,
            :final candidate,
            :final destination,
            :final worktreePath,
            :final destinationWorktreePath,
          ) =>
            {
              'paths': paths,
              'candidate': candidate,
              'destination': destination,
              'source': worktreePath,
              'worktree': destinationWorktreePath,
            },
          WorkflowGitPromotionConflict(:final conflictingFiles, :final details) => {
            'files': conflictingFiles,
            'details': details,
          },
          WorkflowGitPromotionError(:final message) => {'error': message},
          WorkflowGitPromotionSerializeRemaining() => {'serialize': true},
        };
      },
    );
    return WorkflowEffectResult.promote(saved);
  }
}
