import 'dart:io' show FileSystemException;

import 'workflow_definition.dart' show WorkflowDefinition;
import 'workflow_run.dart' show WorkflowRun;
import 'workflow_run_repository.dart';

import 'package:logging/logging.dart';

import 'workflow_context.dart';
import 'workflow_context_persistence.dart';
import 'workflow_effect_result.dart';
import 'workflow_git_effects.dart';
import 'workflow_execution_surface_hold.dart';
import 'workflow_gate_feedback.dart' show workflowRunProjectId;
import 'workflow_git_port.dart' show WorkflowGitException;
import 'workflow_publish_choice.dart';
import 'workflow_pull_request.dart';
import 'workflow_turn_adapter.dart';
import 'workflow_view_helpers.dart' show workflowContextValue;

final _log = Logger('WorkflowGitLifecycle');
const _integrationBranchKey = '_workflow.git.integration_branch';

/// The local branch a retry reuses when Git initialization is already confirmed.
String? workflowIntegrationBranch(WorkflowRun run) => workflowContextValue(run, _integrationBranchKey) as String?;

/// Initializes workflow-owned git state when configured.
Future<String?> initializeWorkflowGit({
  required WorkflowRun run,
  required WorkflowDefinition definition,
  required WorkflowContext context,
  required WorkflowTurnAdapter? turnAdapter,
  required WorkflowRunRepository repository,
  required Future<void> Function(String runId, WorkflowContext context) persistContext,
  required String? Function(WorkflowRun run, WorkflowContext context) workflowProjectId,
  required bool Function(WorkflowDefinition definition, WorkflowContext context) requiresPerMapItemGitIsolation,
}) async {
  final strategy = definition.gitStrategy;
  if (strategy == null || strategy.integrationBranch != true) return null;
  final initializeGit = turnAdapter?.initializeWorkflowGit;
  if (initializeGit == null) return null;

  final projectId = workflowProjectId(run, context);
  if (projectId == null || projectId.isEmpty) return null;
  final baseRef = (context.variables['BRANCH']?.trim().isNotEmpty ?? false) ? context.variables['BRANCH']!.trim() : '';

  try {
    final perMapItem = requiresPerMapItemGitIsolation(definition, context);
    final initialized = await repository.dispatch(run.id, 'initialize', [projectId, baseRef, perMapItem], (_) async {
      final result = await initializeGit(runId: run.id, projectId: projectId, baseRef: baseRef, perMapItem: perMapItem);
      return {'branch': result.integrationBranch, 'note': result.note};
    });
    final result = WorkflowEffectResult.initialize(initialized);
    context[_integrationBranchKey] = result.integrationBranch;
    if (result.note != null && result.note!.isNotEmpty) {
      context['_workflow.git.note'] = result.note!;
    }
    await persistContext(run.id, context);
    final refreshedRun = (await repository.getById(run.id)) ?? run;
    await repository.updateOwned(
      refreshedRun.copyWith(
        contextJson: {...privateContextEntries(refreshedRun.contextJson), ...context.toJson()},
        updatedAt: DateTime.now(),
      ),
    );
    return null;
  } on WorkflowGitException catch (e) {
    return 'workflow git initialization failed: $e';
  } on FormatException catch (e) {
    return 'workflow git initialization failed: $e';
  }
}

/// Asks the host to publish [branch], which holds the run's work, and records the outcome under the `publish.*` keys of [context].
///
/// A host that cannot be asked, or that throws, is a failed publish. The caller persists [context] and decides what a
/// held one means for the run.
Future<WorkflowGitPublishResult> publishWorkBranch({
  required WorkflowRun run,
  required WorkflowDefinition definition,
  required WorkflowContext context,
  required WorkflowTurnAdapter? turnAdapter,
  required String? Function(WorkflowRun run, WorkflowContext context) workflowProjectId,
  required String branch,
  required WorkflowRunRepository repository,
  required bool pushOnly,
  WorkflowPullRequest? pullRequest,
}) async {
  final projectId = workflowProjectId(run, context) ?? '';
  WorkflowGitPublishResult failed(String error) => WorkflowGitPublishResult(
    status: WorkflowPublishStatus.failed,
    branch: branch,
    remote: '',
    prUrl: '',
    error: error,
  );

  WorkflowGitPublishResult result;
  final publish = turnAdapter?.publishWorkflowBranch;
  if (publish == null) {
    result = failed('workflow publish is enabled but host publish callback is not configured');
  } else if (projectId.isEmpty) {
    result = failed('workflow publish requires PROJECT to be set');
  } else if (branch.isEmpty) {
    result = failed('workflow publish could not resolve a branch to publish');
  } else {
    _log.info("Workflow '${run.id}': ${pushOnly ? 'pushing' : 'publishing'} branch '$branch' for project '$projectId'");
    try {
      final candidate = workflowApprovedCandidate((await repository.getById(run.id) ?? run).contextJson);
      final pullRequestBase = definition.variables.containsKey('BASE_BRANCH') ? context.variables['BASE_BRANCH'] : null;
      final saved = await repository.dispatch(
        run.id,
        'publish:$candidate',
        [
          projectId,
          branch,
          pullRequest?.title,
          pullRequest?.body,
          pullRequest?.handoff?.digest,
          pullRequestBase,
          pushOnly,
          candidate,
        ],
        (_) async {
          final result = await publish(
            runId: run.id,
            projectId: projectId,
            branch: branch,
            pullRequestBase: pullRequestBase,
            pushOnly: pushOnly,
            pullRequest: pullRequest,
          );
          return {
            'status': result.status.name,
            'branch': result.branch,
            'remote': result.remote,
            'prUrl': result.prUrl,
            'error': result.error,
            'heldPaths': result.heldPaths,
            'heldCandidate': result.heldCandidate,
            'heldDestination': result.heldDestination,
            'heldWorktreePath': result.heldWorktreePath,
            'warnings': result.warnings,
          };
        },
      );
      result = WorkflowEffectResult.publish(saved);
    } on WorkflowRunOwnershipLost {
      rethrow;
    } catch (e, st) {
      _log.severe("Workflow '${run.id}': publish threw exception for branch '$branch'", e, st);
      result = failed('$e');
    }
  }
  context['publish.status'] = result.status.toJson();
  context['publish.branch'] = result.branch;
  context['publish.remote'] = result.remote;
  if (!pushOnly) context['publish.pr_url'] = result.prUrl;
  final error = result.error;
  if (error == null || error.isEmpty) {
    context.remove('publish.error');
  } else {
    context['publish.error'] = error;
  }
  return result;
}

/// Runs deterministic publish of [branch], which holds the completed run's work.
Future<String?> runDeterministicPublish({
  required WorkflowRun run,
  required WorkflowDefinition definition,
  required WorkflowContext context,
  required WorkflowTurnAdapter? turnAdapter,
  required WorkflowRunRepository repository,
  required Future<void> Function(String runId, WorkflowContext context) persistContext,
  required String? Function(WorkflowRun run, WorkflowContext context) workflowProjectId,
  required String branch,
}) async {
  WorkflowPullRequest? pullRequest;
  final pullRequestKey = definition.gitStrategy?.publishPullRequest;
  if (pullRequestKey != null) {
    final handoff = context[pullRequestKey];
    if (handoff == null || handoff is String && handoff.trim().isEmpty) {
      return _missingHandoffError(definition, context, pullRequestKey);
    }
    try {
      pullRequest = await workflowPullRequestFrom(handoff);
    } on FormatException catch (error) {
      return 'workflow publish could not read the pull request in context "$pullRequestKey": ${error.message}';
    } on FileSystemException catch (error) {
      return 'workflow publish could not read the pull request in context "$pullRequestKey": ${error.message} '
          '(${error.path})';
    }
  }

  try {
    final result = await publishWorkBranch(
      run: run,
      definition: definition,
      context: context,
      turnAdapter: turnAdapter,
      workflowProjectId: workflowProjectId,
      branch: branch,
      repository: repository,
      pushOnly: false,
      pullRequest: pullRequest,
    );
    if (result.status == WorkflowPublishStatus.held) {
      final candidate = result.heldCandidate;
      if (candidate == null || candidate.isEmpty) return 'publish hold is missing its Git candidate';
      context.executionSurfaceHold = WorkflowExecutionSurfaceHold(
        branch: branch,
        paths: result.heldPaths,
        candidate: candidate,
        publish: true,
        destination: result.heldDestination,
        worktreePath: result.heldWorktreePath,
        attachments: [...?pullRequest?.handoff?.attachments.map((attachment) => attachment.path)],
      );
    }
    if (result.warnings.isNotEmpty) {
      context['publish.warnings'] = result.warnings;
      for (final warning in result.warnings) {
        _log.warning("Workflow '${run.id}': publish of '$branch': $warning");
      }
    }
    await _persistPublishOutcome(run, context, repository: repository, persistContext: persistContext);
    if (result.status == WorkflowPublishStatus.held) return null;
    if (result.status == WorkflowPublishStatus.failed) {
      _log.warning("Workflow '${run.id}': publish failed for branch '$branch': ${result.error ?? 'unknown error'}");
      return 'publish failed: ${result.error ?? 'unknown error'}';
    }
    if (result.status == WorkflowPublishStatus.unchanged) {
      _log.info("Workflow '${run.id}': branch '$branch' changes nothing, so nothing was published");
      return null;
    }
    _log.info(
      "Workflow '${run.id}': publish succeeded — branch '${result.branch}' pushed to '${result.remote}'"
      '${result.prUrl.isNotEmpty ? ', PR: ${result.prUrl}' : ''}',
    );
    return null;
  } on WorkflowRunOwnershipLost {
    rethrow;
  } catch (e, st) {
    _log.severe("Workflow '${run.id}': could not record the publish of branch '$branch'", e, st);
    return 'publish failed: $e';
  }
}

String _missingHandoffError(WorkflowDefinition definition, WorkflowContext context, String pullRequestKey) {
  final producers = definition.publishHandoffProducers
      .map((step) {
        final reason = context['step.${step.id}.outcome.reason']?.toString() ?? '';
        return reason.isEmpty ? 'step "${step.id}"' : 'step "${step.id}" ($reason)';
      })
      .join(', ');
  return 'workflow publish has no pull request to open: "$pullRequestKey" is empty after $producers';
}

Future<void> _persistPublishOutcome(
  WorkflowRun run,
  WorkflowContext context, {
  required WorkflowRunRepository repository,
  required Future<void> Function(String runId, WorkflowContext context) persistContext,
}) async {
  await persistContext(run.id, context);
  final refreshedRun = (await repository.getById(run.id)) ?? run;
  await repository.updateOwned(
    refreshedRun.copyWith(
      contextJson: {...privateContextEntries(refreshedRun.contextJson), ...context.toJson()},
      updatedAt: DateTime.now(),
    ),
  );
}

/// Ends a run whose publish choice is `local`: lands its integration branch on the Project Base Branch and records
/// where the work is.
///
/// [workBranch] holds the work and is empty when an inline run's checkout stands on no branch. Work the host cannot
/// land stays there with a recorded reason, as does the work of a run without an integration branch whose worktree got
/// a branch of its own: the user has `BRANCH` checked out, and such a run never moves it. Returns an error only when
/// the host could not even commit the work, so the caller must keep the run's worktrees.
Future<String?> runLocalEnding({
  required WorkflowRun run,
  required WorkflowContext context,
  required WorkflowTurnAdapter? turnAdapter,
  required WorkflowRunRepository repository,
  required Future<void> Function(String runId, WorkflowContext context) persistContext,
  required String? Function(WorkflowRun run, WorkflowContext context) workflowProjectId,
  required String workBranch,
}) async {
  final baseRef = context.variables['BRANCH']?.trim() ?? '';
  final integrationBranch = (context[_integrationBranchKey] as String?)?.trim() ?? '';
  final inline = integrationBranch.isEmpty && isInlineWorkflowRun(run);
  var branch = workBranch;
  if (inline && branch.isEmpty) context[workflowPublishLocalReasonKey] = workflowDetachedLocalReason;
  if (!inline && branch != baseRef) {
    final land = turnAdapter?.landWorkflowBranch;
    final String? keptReason;
    try {
      if (land == null) {
        keptReason = 'this runtime cannot move "$baseRef" forward to the result';
      } else {
        final projectId = workflowProjectId(run, context) ?? '';
        final moveBase = integrationBranch.isNotEmpty;
        final saved = await repository.dispatch(run.id, 'land', [projectId, branch, baseRef, moveBase], (_) async {
          final result = await land(
            runId: run.id,
            projectId: projectId,
            branch: branch,
            baseRef: baseRef,
            moveBase: moveBase,
          );
          return {'keptReason': result.keptReason};
        });
        keptReason = WorkflowEffectResult.land(saved).keptReason;
      }
    } on WorkflowRunOwnershipLost {
      rethrow;
    } catch (e, st) {
      _log.severe("Workflow '${run.id}': local ending threw for branch '$branch'", e, st);
      return 'local ending failed: $e';
    }
    if (keptReason == null) {
      branch = baseRef;
    } else {
      context[workflowPublishLocalReasonKey] = keptReason;
    }
  }
  context['publish.status'] = WorkflowPublishChoice.local.name;
  if (branch.isEmpty) {
    context.remove('publish.branch');
  } else {
    context['publish.branch'] = branch;
  }
  await _persistPublishOutcome(run, context, repository: repository, persistContext: persistContext);
  final reason = context[workflowPublishLocalReasonKey];
  _log.info("Workflow '${run.id}': ended locally on '$branch'${reason == null ? '' : ' – $reason'}");
  return null;
}

/// Cleans up workflow-owned git worktrees through the host adapter.
Future<void> cleanupWorkflowGit({
  required WorkflowRunRepository repository,
  required WorkflowRun run,
  required WorkflowTurnAdapter? turnAdapter,
  required bool preserveWorktrees,
}) async {
  final cleanup = turnAdapter?.cleanupWorkflowGit;
  if (cleanup == null) return;
  final projectId = workflowRunProjectId(run);
  if (projectId == null) return;
  try {
    await repository.cleanupGit(run, projectId, preserveWorktrees, cleanup);
  } on WorkflowGitException catch (e, st) {
    _log.warning("Workflow '${run.id}' cleanup callback failed: $e", e, st);
  } on FormatException catch (e, st) {
    _log.warning("Workflow '${run.id}' cleanup callback failed: $e", e, st);
  }
}

/// [error], the failure of [run], followed by the worktrees its cleanup leaves in place because they hold uncommitted
/// changes.
Future<String> withKeptWorktrees(WorkflowRun run, String error, {required WorkflowTurnAdapter? turnAdapter}) async {
  final uncommittedWorktrees = turnAdapter?.uncommittedWorktrees;
  if (uncommittedWorktrees == null) return error;
  final List<String> paths;
  try {
    paths = await uncommittedWorktrees(runId: run.id, projectId: workflowRunProjectId(run) ?? '');
  } catch (lookupError) {
    _log.warning("Workflow '${run.id}': could not look for uncommitted changes in its worktrees: $lookupError");
    return error;
  }
  if (paths.isEmpty) return error;
  return '${asSentence(error)} Uncommitted changes are kept in ${paths.map((path) => '"$path"').join(', ')}.';
}

/// [text] with the full stop a following sentence needs.
String asSentence(String text) => text.endsWith('.') ? text : '$text.';
