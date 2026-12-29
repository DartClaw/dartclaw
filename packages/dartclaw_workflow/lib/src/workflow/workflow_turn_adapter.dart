import 'improvement_proposals.dart' show WorkflowRecordImprovementProposals;
import 'workflow_definition.dart' show WorkflowDefinition;
import 'workflow_pull_request.dart' show WorkflowPullRequest;
import 'workflow_run.dart' show WorkflowWorktreeBinding;

/// Adapter for the turn execution capabilities used by workflow follow-up prompts.
///
/// This keeps the workflow package independent from the concrete server-side
/// `TurnManager` implementation while still allowing the server and CLI to
/// wire their existing turn infrastructure in.
class WorkflowTurnOutcome {
  /// Normalized turn status name.
  final String status;

  const new({required this.status});
}

/// Result of creating or resolving workflow-owned integration branch state.
class WorkflowGitIntegrationBranchResult {
  /// Feature/integration branch that map-item branches promote into.
  final String integrationBranch;

  /// Optional human-readable note about branch behavior.
  final String? note;

  const new({required this.integrationBranch, this.note});
}

/// Result of promoting a story/task branch into the integration branch.
sealed class WorkflowGitPromotionResult {
  const new();
}

class WorkflowGitPromotionSuccess extends WorkflowGitPromotionResult {
  final String commitSha;

  const new({required this.commitSha});
}

/// Promotion stopped before commits or merge until a person approves [candidate].
class WorkflowGitPromotionHeld extends WorkflowGitPromotionResult {
  /// Execution-surface paths in the candidate that need a person's review.
  final List<String> paths;

  /// Identity of the reviewed source, base and operation; approval must match it.
  final String candidate;

  /// Integration branch the promotion would merge into, when known.
  final String? destination;

  /// Worktree holding the source branch, when it is checked out.
  final String? worktreePath;

  /// Worktree holding [destination], when it is checked out.
  final String? destinationWorktreePath;

  const new(this.paths, {required this.candidate, this.destination, this.worktreePath, this.destinationWorktreePath});
}

class WorkflowGitPromotionConflict extends WorkflowGitPromotionResult {
  final List<String> conflictingFiles;
  final String details;

  const new({required this.conflictingFiles, required this.details});
}

class WorkflowGitPromotionError extends WorkflowGitPromotionResult {
  final String message;

  const new(this.message);
}

/// Sentinel returned by `_handleMergeResolveEscalation` when `serializeRemaining`
/// fires. The outer loop observes this to drain siblings and re-queue.
class WorkflowGitPromotionSerializeRemaining extends WorkflowGitPromotionResult {
  const new();
}

/// Workflow publish status.
enum WorkflowPublishStatus {
  success,
  manual,
  held,
  failed;

  String toJson() => name;

  static WorkflowPublishStatus fromJson(String value) => WorkflowPublishStatus.values.byName(value);
}

/// Result of deterministic workflow publish.
class WorkflowGitPublishResult {
  /// Outcome of the host publish boundary.
  final WorkflowPublishStatus status;

  /// Branch that was published.
  final String branch;

  /// Remote used for publish (typically `origin`).
  final String remote;

  /// PR URL when available; empty for branch-only publish.
  final String prUrl;

  /// Error detail for failed publish.
  final String? error;

  /// Paths requiring person review before publish can proceed.
  final List<String> heldPaths;

  /// Identity of the Git candidate that requires review when [status] is held.
  final String? heldCandidate;

  /// Remote ref (`<remote>/<branch>`) the held publish would push to, when known.
  final String? heldDestination;

  /// Worktree whose contents make up [heldCandidate], when known.
  final String? heldWorktreePath;

  /// What a successful delivery left undone without failing, such as an attachment it could not upload, one line
  /// each with its reason.
  final List<String> warnings;

  const new({
    required this.status,
    required this.branch,
    required this.remote,
    required this.prUrl,
    this.error,
    this.heldPaths = const [],
    this.heldCandidate,
    this.heldDestination,
    this.heldWorktreePath,
    this.warnings = const [],
  });
}

/// Where the work of a run that ends locally came to rest.
class WorkflowGitLandingResult {
  /// Why the work stays on the branch the run worked on, or null when the base branch holds it.
  final String? keptReason;

  /// The base branch holds the run's result.
  const new landed() : keptReason = null;

  /// The work stays, committed, on the branch the run worked on.
  const new kept(String this.keptReason);
}

/// Resolved workflow start contract values produced by host-side preflight.
class WorkflowStartResolution {
  /// Effective project id to use for this run.
  final String? projectId;

  /// Effective branch/ref to use for this run.
  final String? branch;

  /// The Pull-Request Base of a run that may publish and whose definition declares `BASE_BRANCH`; null for any other.
  final String? pullRequestBase;

  /// Whether the run works in a checkout its user works in, so it can end without publishing.
  final bool localEndingAvailable;

  const new({this.projectId, this.branch, this.pullRequestBase, this.localEndingAvailable = true});
}

typedef WorkflowExecuteTurn = void Function(
  String sessionId,
  String turnId,
  List<Map<String, dynamic>> messages, {
  required String source,
});

/// Bundle of callbacks required for workflow continuation turns and map-step
/// concurrency budgeting.
class WorkflowTurnAdapter {
  final Future<String> Function(String sessionId) reserveTurn;
  final Future<String> Function(String sessionId, String workflowWorkspaceDir)? reserveTurnWithWorkflowWorkspaceDir;
  final WorkflowExecuteTurn executeTurn;
  final Future<WorkflowTurnOutcome> Function(String sessionId, String turnId) waitForOutcome;
  final int? Function()? availableRunnerCount;
  final String? workflowWorkspaceDir;

  /// Binds a start to its project and refs, or refuses it before a run exists.
  ///
  /// `mayPublish` answers whether the run can still publish once the host says whether it can end locally. A run that
  /// cannot needs no remote and no Pull-Request Base.
  final Future<WorkflowStartResolution> Function(
    WorkflowDefinition definition,
    Map<String, String> variables, {
    String? projectId,
    bool allowDirtyLocalPath,
    required bool Function({required bool localEndingAvailable}) mayPublish,
  })?
  resolveStartContext;
  final Future<WorkflowGitIntegrationBranchResult> Function({
    required String runId,
    required String projectId,
    required String baseRef,
    required bool perMapItem,
  })?
  initializeWorkflowGit;

  final Future<WorkflowGitPromotionResult> Function({
    required String runId,
    required String projectId,
    required String branch,
    required String integrationBranch,
    required String strategy,
    String? storyId,
  })?
  promoteWorkflowBranch;

  /// [pullRequest] is the step-authored pull request when the definition
  /// declares `gitStrategy.publish.pullRequest`; null otherwise.
  /// [pullRequestBase] is the run's `BASE_BRANCH`, or null when the definition
  /// declares none and the host picks the default. [pushOnly] runs every check
  /// of a publish and pushes the branch, but opens no pull request.
  final Future<WorkflowGitPublishResult> Function({
    required String runId,
    required String projectId,
    required String branch,
    required String? pullRequestBase,
    required bool pushOnly,
    WorkflowPullRequest? pullRequest,
  })?
  publishWorkflowBranch;

  /// Moves [baseRef] in the local repository forward to [branch]'s result, pending changes of its worktree included,
  /// or leaves the committed result on [branch] and says why. Without [moveBase] it leaves [baseRef] as it is, so the
  /// result has landed only when [baseRef] already holds it.
  ///
  /// Throws when the pending changes cannot be committed; [branch]'s worktree then holds the only copy.
  final Future<WorkflowGitLandingResult> Function({
    required String runId,
    required String projectId,
    required String branch,
    required String baseRef,
    required bool moveBase,
  })?
  landWorkflowBranch;

  /// Creates the worktree of [binding] again when its directory is gone, on the branch the binding records or, when that
  /// is gone too, from [baseRef], and returns its path.
  ///
  /// The engine asks for it before a step that runs in the worktree without a task; a task's own dispatch does the same.
  final Future<String> Function({
    required String projectId,
    required WorkflowWorktreeBinding binding,
    required String? baseRef,
  })?
  restoreWorktree;

  /// The worktrees of [runId] that hold changes no commit has, or that Git cannot read.
  ///
  /// The cleanup of a failed run leaves them in place.
  final Future<List<String>> Function({required String runId, required String projectId})? uncommittedWorktrees;
  final Future<void> Function({
    required String runId,
    required String projectId,
    required String status,
    required bool preserveWorktrees,
  })?
  cleanupWorkflowGit;

  /// Whether [branch] holds commits that [cleanupWorkflowGit] would keep it for: some are not on the run's `BRANCH` or
  /// `origin`'s copy of it.
  final Future<bool> Function({required String runId, required String projectId, required String branch})?
  workflowBranchHoldsUndeliveredWork;

  /// Cleanup triple for merge-resolve retry: `git merge --abort` (best-effort)
  /// + `git reset --hard <sha>` + `git clean -fd`, inside `_workflowGitRepoLock`.
  ///
  /// Returns null on success. Returns an error string when any non-best-effort
  /// step fails; callers must treat that as a hard workflow failure.
  final Future<String?> Function({required String projectId, required String branch, required String preAttemptSha})?
  cleanupWorktreeForRetry;

  /// Returns the current HEAD SHA of [branch] in [projectId]'s worktree via
  /// `git rev-parse <branch>`. Returns null when the ref cannot be resolved.
  final Future<String?> Function({required String projectId, required String branch})? captureWorkflowBranchSha;

  /// Atomically captures HEAD SHA, checks dirty state, and (if dirty) runs
  /// the cleanup triple — all under a single repo lock.
  ///
  /// Returns `({sha, isDirty, cleanupError})`. Use this instead of calling
  /// [captureWorkflowBranchSha] + [cleanupWorktreeForRetry] separately to
  /// avoid a mutation window between the two lock acquisitions.
  final Future<({String? sha, bool isDirty, String? cleanupError})> Function({
    required String projectId,
    required String branch,
    String? preAttemptSha,
  })?
  captureAndCleanWorktreeForRetry;

  /// Runs [body] under the same repo lock that protects this project's git
  /// metadata, holding the lock for the full duration of [body].
  ///
  /// Used by the merge-resolve attempt loop to wrap one attempt's
  /// `capture+clean → skill invocation → outcome read → promotion retry`
  /// chain so no concurrent sibling promotion can mutate the integration
  /// branch mid-resolution.
  ///
  /// The lock is reentrant within the body's zone, so inner primitives
  /// (e.g. [captureAndCleanWorktreeForRetry], [promoteWorkflowBranch]) that
  /// take the same lock on their own continue to work without modification.
  final Future<T> Function<T>({required String projectId, required Future<T> Function() body})?
  runResolverAttemptUnderLock;

  /// Hands a completing run's `improvement_proposals` to the host; null on a runtime with no proposal store, where
  /// such a run fails at completion.
  final WorkflowRecordImprovementProposals? recordImprovementProposals;

  const new({
    required this.reserveTurn,
    this.reserveTurnWithWorkflowWorkspaceDir,
    required this.executeTurn,
    required this.waitForOutcome,
    this.availableRunnerCount,
    this.workflowWorkspaceDir,
    this.resolveStartContext,
    this.initializeWorkflowGit,
    this.promoteWorkflowBranch,
    this.publishWorkflowBranch,
    this.landWorkflowBranch,
    this.restoreWorktree,
    this.uncommittedWorktrees,
    this.cleanupWorkflowGit,
    this.workflowBranchHoldsUndeliveredWork,
    this.cleanupWorktreeForRetry,
    this.captureWorkflowBranchSha,
    this.captureAndCleanWorktreeForRetry,
    this.runResolverAttemptUnderLock,
    this.recordImprovementProposals,
  });
}
