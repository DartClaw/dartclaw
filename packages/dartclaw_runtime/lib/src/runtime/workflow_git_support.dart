import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../task/execution_surface.dart';
import '../task/host_worktree_git.dart';
import '../task/remote_push_service.dart'
    show gitBranchName, pinnedBranchPushArguments, redactGitDestination, resolveWorkflowPushDestination;

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show ArtifactKind, RepoLock, Task, WorkflowTaskService;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show
        MergeConflict,
        MergeExecutor,
        MergeStrategy,
        MergeSuccess,
        PushAuthFailure,
        PushError,
        PushRejected,
        PushResult,
        PushSuccess;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        isWorkflowOwnedBranch,
        resolveIntegrationBranchName,
        WorkflowGitLandingResult,
        WorkflowGitPromotionConflict,
        WorkflowGitPromotionHeld,
        WorkflowGitPromotionError,
        WorkflowGitPromotionResult,
        WorkflowGitPromotionSuccess,
        WorkflowPublishStatus,
        WorkflowGitPublishResult,
        WorkflowPullRequestHandoff,
        WorkflowRun;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

part 'workflow_git_candidate.dart';

final _workflowGitRepoLock = RepoLock();
final _workflowGitSupportLog = Logger('WorkflowGitSupport');

Future<Set<String>> workflowPushedBranches(WorkflowTaskService taskService, List<Task> tasks) async {
  final branches = <String>{};
  for (final task in tasks) {
    final artifacts = await taskService.listArtifacts(task.id);
    for (final artifact in artifacts) {
      if (artifact.kind == ArtifactKind.branch && artifact.path.trim().isNotEmpty) {
        branches.add(artifact.path.trim());
      }
    }
  }
  return branches;
}

Future<String?> restoreCheckoutBeforeWorkflowBranchDeletion({
  required String projectDir,
  required Set<String> workflowBranches,
  required String? restoreRef,
}) async {
  final current = await runGit(['symbolic-ref', '--quiet', '--short', 'HEAD'], workingDirectory: projectDir);
  if (current.exitCode != 0) return null;

  final currentBranch = (current.stdout as String).trim();
  if (currentBranch.isEmpty || !workflowBranches.contains(currentBranch)) return null;

  final target = restoreRef?.trim();
  if (target == null || target.isEmpty) {
    return 'project checkout is on workflow branch "$currentBranch" but no restore ref was available';
  }
  final safeTarget = normalizeGitRefOperand(target, label: 'workflow restore ref');
  if (target == currentBranch) {
    return 'project checkout is on workflow branch "$currentBranch" and restore ref points to the same branch';
  }

  final dirty = await runHostWorktreeGit(['status', '--porcelain', '--untracked-files=all'], projectDir: projectDir);
  if (dirty.exitCode != 0) {
    return 'failed to inspect project checkout before restoring from workflow branch "$currentBranch": '
        '${_processFailureDetail(dirty)}';
  }
  if ((dirty.stdout as String).trim().isNotEmpty) {
    return 'project checkout is on workflow branch "$currentBranch" with uncommitted changes; '
        'leaving checkout in place to avoid data loss';
  }

  final switched = await _switchToRestoreRef(projectDir: projectDir, target: safeTarget);
  if (switched.exitCode == 0) {
    _workflowGitSupportLog.info('Restored project checkout from workflow branch "$currentBranch" to "$target"');
    return null;
  }

  final stderr = (switched.stderr as String).trim();
  final stdout = (switched.stdout as String).trim();
  final detail = stderr.isNotEmpty ? stderr : stdout;
  return 'failed to restore project checkout from "$currentBranch" to "$target": $detail';
}

Future<ProcessResult> _switchToRestoreRef({required String projectDir, required String target}) async {
  final safeTarget = normalizeGitRefOperand(target, label: 'workflow restore ref');
  final direct = await runHostWorktreeGit(['switch', '--', safeTarget], projectDir: projectDir);
  if (direct.exitCode == 0) return direct;

  if (_isRemoteTrackingRef(safeTarget)) {
    return runHostWorktreeGit(['switch', '--detach', '--', safeTarget], projectDir: projectDir);
  }

  return direct;
}

bool _isRemoteTrackingRef(String ref) {
  return ref.startsWith('origin/') || ref.startsWith('refs/remotes/origin/');
}

String _processFailureDetail(ProcessResult result) {
  final stderr = (result.stderr as String).trim();
  final stdout = (result.stdout as String).trim();
  final detail = stderr.isNotEmpty ? stderr : stdout;
  return detail.isEmpty ? 'exit=${result.exitCode}' : 'exit=${result.exitCode}: $detail';
}

Future<ProcessResult> runWorkflowGitCommand(List<String> args, {required String workingDirectory}) {
  return runHostWorktreeGit(args, projectDir: workingDirectory);
}

String workflowGitFailureDetail(ProcessResult result) => _processFailureDetail(result);

/// The default branch `origin` names: the one the checkout in [projectDir] recorded as `origin/HEAD`, else the remote's
/// own answer. When neither names one, `problem` says why.
///
/// A start waits for this, so neither Git nor SSH may prompt, and it waits at most [timeout].
Future<({String? branch, String? problem})> originDefaultBranch(
  String projectDir, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  const recordedPrefix = 'refs/remotes/origin/';
  const advertised = 'ref: refs/heads/';
  try {
    final recorded = await runWorkflowGitCommand([
      'symbolic-ref',
      '--quiet',
      '${recordedPrefix}HEAD',
    ], workingDirectory: projectDir);
    final target = (recorded.stdout as String).trim();
    if (recorded.exitCode == 0 && target.startsWith(recordedPrefix)) {
      return (branch: target.substring(recordedPrefix.length), problem: null);
    }

    // Remote transport: a proxy or credential helper may be set in the system config only.
    final asked = await runHostWorktreeGit(
      ['ls-remote', '--symref', 'origin', 'HEAD'],
      projectDir: projectDir,
      plan: const InlineProcessEnvironmentPlan({
        'GIT_TERMINAL_PROMPT': '0',
        'GCM_INTERACTIVE': 'never',
        // Answers SSH's questions with a failure. `GIT_SSH_COMMAND` would override the user's `core.sshCommand`.
        'SSH_ASKPASS': 'false',
        'SSH_ASKPASS_REQUIRE': 'force',
      }),
      noSystemConfig: false,
    ).timeout(timeout);
    if (asked.exitCode != 0) {
      return (branch: null, problem: 'asking origin failed (${_processFailureDetail(asked)})');
    }
    final symref = const LineSplitter()
        .convert(asked.stdout as String)
        .where((line) => line.startsWith(advertised))
        .firstOrNull;
    return symref == null
        ? (branch: null, problem: 'origin names none')
        : (branch: symref.substring(advertised.length).split('\t').first, problem: null);
  } on TimeoutException {
    return (branch: null, problem: 'origin did not answer within ${timeout.inSeconds} s');
  } on ProcessException catch (error) {
    return (branch: null, problem: 'Git could not run (${error.message})');
  }
}

Future<bool> workflowLocalRefExists(String workingDirectory, String ref) async {
  final safeRef = normalizeGitRefOperand(ref, label: 'workflow ref');
  final candidates = <String>{safeRef};
  if (!safeRef.startsWith('origin/') && !safeRef.startsWith('refs/')) {
    candidates.add('origin/$safeRef');
  }
  for (final candidate in candidates) {
    try {
      final result = await runGit(['rev-parse', '--verify', '--quiet', candidate], workingDirectory: workingDirectory);
      if (result.exitCode == 0) return true;
    } on ProcessException {
      return false;
    }
  }
  return false;
}

/// Whether a workflow's integration branch is cut from the project's *remote*
/// state rather than its local one.
///
/// True only for the connected lane against a remote-backed project, where the
/// project is remote-authoritative. The local posture — `localFallbackDir`
/// non-null, i.e. a run composed through `stageHeadless` against the invocation
/// repository — always cuts from the local ref: prefixing `origin/` there would
/// base every step on the last *pushed* commit, so a locally committed change
/// is invisible to the whole run and the step reports the file missing.
bool workflowBranchFollowsRemote({required String? localFallbackDir, required String projectRemoteUrl}) =>
    localFallbackDir == null && projectRemoteUrl.trim().isNotEmpty;

/// Whether a run on [project] works in a checkout its user works in, rather than in a clone DartClaw made from the
/// project's remote.
///
/// Such a run can end locally, and publishes through the checkout's own `origin`. Unlike
/// [workflowBranchFollowsRemote] it does not depend on the lane: a standalone run on a remote-backed project works in
/// DartClaw's clone too.
bool workflowProjectHasNoRemote(Project? project) => project == null || project.remoteUrl.trim().isEmpty;

Future<void> ensureWorkflowLocalBranch({
  required String projectDir,
  required String branch,
  required String baseRef,
  bool remoteBacked = false,
}) async {
  final safeBranch = normalizeGitRefOperand(branch, label: 'workflow branch');
  final safeBaseRef = normalizeGitRefOperand(baseRef, label: 'workflow base ref');
  final normalizedBaseRef = remoteBacked && !safeBaseRef.startsWith('origin/') ? 'origin/$safeBaseRef' : safeBaseRef;
  final existing = await runGit(['rev-parse', '--verify', safeBranch], workingDirectory: projectDir);
  if (existing.exitCode == 0) {
    return;
  }
  final create = await runHostWorktreeGit(['branch', '--', safeBranch, normalizedBaseRef], projectDir: projectDir);
  if (create.exitCode != 0) {
    final stderr = (create.stderr as String).trim();
    throw StateError('Failed to create workflow branch "$safeBranch" from "$normalizedBaseRef": $stderr');
  }
}

class WorkflowGitCleanupPlan {
  final String projectDir;
  final Set<String> worktreePaths;
  final Set<String> branches;

  const new({required this.projectDir, required this.worktreePaths, required this.branches});

  /// The [worktreePaths] that hold changes no commit has. One Git cannot read counts, because losing work is worse than
  /// leaving a directory behind; one that is gone does not.
  Future<List<String>> uncommittedWorktrees() async => [
    for (final path in worktreePaths)
      if (await _holdsUncommittedChanges(projectDir: projectDir, worktreePath: path)) path,
  ];

  /// The worktrees a cleanup of [run] leaves in place: the [uncommittedWorktrees] of a failed run, since they can be the
  /// only copy of its work. Every other run keeps none.
  Future<List<String>> keptWorktrees(WorkflowRun? run) async =>
      _keepsUncommittedWork(run) ? await uncommittedWorktrees() : const [];

  /// The local branches checked out in [worktrees], by the project's own record of them.
  Future<Set<String>> branchesCheckedOutIn(Iterable<String> worktrees) async {
    final keys = {for (final path in worktrees) _directoryKey(path)};
    return {
      for (final worktree in await _listWorktrees(projectDir))
        if (keys.contains(_directoryKey(worktree.path))) ?worktree.branch,
    };
  }
}

/// Whether [run] failed, or ended otherwise after a landing or publish that failed, as a cancelled retry does.
bool _keepsUncommittedWork(WorkflowRun? run) {
  if (run?.status == WorkflowRunStatus.failed) return true;
  final context = run?.contextJson['data'];
  return context is Map && context['publish.status'] == WorkflowPublishStatus.failed.name;
}

Future<bool> _holdsUncommittedChanges({required String projectDir, required String worktreePath}) async {
  if (!Directory(worktreePath).existsSync()) return false;
  try {
    final status = await runHostWorktreeGit(
      ['status', '--porcelain', '--untracked-files=all'],
      projectDir: projectDir,
      worktreePath: worktreePath,
    );
    return status.exitCode != 0 || (status.stdout as String).trim().isNotEmpty;
  } catch (error) {
    _workflowGitSupportLog.info('Could not read workflow worktree "$worktreePath": $error');
    return true;
  }
}

/// Whether a cleanup that knows only the directory must leave [worktreePath]: the run that owns it has not ended, or its
/// [WorkflowGitCleanupPlan.keptWorktrees] names it, or no task in [tasks] owns it and it holds uncommitted changes.
///
/// Processes with different data directories share one checkout's worktrees, so an unowned one may belong to a failed
/// run that another task store records. [projectDirOf] answers null for a project that is gone.
Future<bool> workflowRunKeepsWorktree(
  String worktreePath, {
  required List<Task> tasks,
  required Future<WorkflowRun?> Function(String runId) runById,
  required Future<String?> Function(String? projectId) projectDirOf,
}) async {
  final key = _directoryKey(worktreePath);
  for (final task in tasks) {
    final path = task.worktreeJson?['path'];
    if (path is! String || _directoryKey(path.trim()) != key) continue;
    final runId = task.workflowRunId;
    if (runId == null) return false;
    final run = await runById(runId);
    if (run != null && !run.status.terminal) return true;
    final projectDir = await projectDirOf(task.projectId);
    // Without the project's repository Git cannot read the worktree.
    if (projectDir == null) return _keepsUncommittedWork(run);
    return (await buildWorkflowCleanupPlan(runId, [task], projectDir: projectDir).keptWorktrees(run)).isNotEmpty;
  }
  final projectDir = await projectDirOf(null);
  return projectDir == null || await _holdsUncommittedChanges(projectDir: projectDir, worktreePath: worktreePath);
}

/// The worktrees and branches a run's cleanup removes from [projectDir].
///
/// A task that ran inline recorded [projectDir] itself and the branch checked
/// out there, which is the user's own unless it is the run's integration
/// branch (always in the plan); neither is the run's to remove. A shared worktree
/// can likewise be attached to a branch the user made, and a run of another
/// repository can share the task store, so only a branch DartClaw named is
/// taken from a task.
WorkflowGitCleanupPlan buildWorkflowCleanupPlan(String runId, List<Task> runTasks, {required String projectDir}) {
  final worktreePaths = <String>{};
  final branches = <String>{
    resolveIntegrationBranchName(runId, perMapItem: false),
    resolveIntegrationBranchName(runId, perMapItem: true),
  };
  final checkout = _directoryKey(projectDir);

  for (final task in runTasks) {
    final worktree = task.worktreeJson;
    if (worktree == null) continue;
    final path = worktree['path'];
    final branch = worktree['branch'];
    if (path is String && path.trim().isNotEmpty && _directoryKey(path.trim()) == checkout) continue;
    if (path is String && path.trim().isNotEmpty) {
      worktreePaths.add(path.trim());
    }
    if (branch is String && isWorkflowOwnedBranch(branch.trim())) {
      branches.add(branch.trim());
    }
  }

  return WorkflowGitCleanupPlan(projectDir: projectDir, worktreePaths: worktreePaths, branches: branches);
}

/// Equal for two spellings of one directory, symlinks included.
String _directoryKey(String path) => _repoLockKey(p.normalize(path));

String _repoLockKey(String projectDir) {
  try {
    return Directory(projectDir).resolveSymbolicLinksSync();
  } on FileSystemException {
    return Directory(projectDir).absolute.path;
  }
}

/// Commits pending changes in the worktree that currently has [branch] checked
/// out, if such a worktree exists and has any unstaged or untracked changes.
Future<void> commitWorkflowWorktreeChangesIfNeeded({
  required String projectDir,
  required String branch,
  required String commitMessage,
  String? expectedTree,
}) async {
  final safeBranch = normalizeGitRefOperand(branch, label: 'workflow branch');
  final worktreePath = await _findWorktreePathForBranch(projectDir: projectDir, branch: safeBranch);
  if (worktreePath == null) {
    return;
  }

  final status = await runHostWorktreeGit(
    ['status', '--porcelain', '--untracked-files=all'],
    projectDir: projectDir,
    worktreePath: worktreePath,
  );
  if (status.exitCode != 0) {
    final stderr = (status.stderr as String).trim();
    throw StateError('Failed to inspect workflow worktree "$worktreePath": $stderr');
  }
  if ((status.stdout as String).trim().isEmpty) {
    return;
  }

  final add = await runHostWorktreeGit(['add', '-A'], projectDir: projectDir, worktreePath: worktreePath);
  if (add.exitCode != 0) {
    final stderr = (add.stderr as String).trim();
    throw StateError('Failed to stage workflow worktree changes in "$worktreePath": $stderr');
  }
  if (expectedTree != null && await _readGit(projectDir, ['write-tree'], worktreePath: worktreePath) != expectedTree) {
    throw StateError('Git staged a different tree for "$branch". Review and commit its changes before retrying.');
  }

  final commit = await runHostWorktreeGit(
    ['commit', '-m', commitMessage],
    projectDir: projectDir,
    worktreePath: worktreePath,
  );
  if (commit.exitCode != 0 && !_isNothingToCommit(commit)) {
    final stderr = (commit.stderr as String).trim();
    final stdout = (commit.stdout as String).trim();
    final detail = stderr.isNotEmpty ? stderr : stdout;
    throw StateError('Failed to commit workflow worktree changes in "$worktreePath": $detail');
  }
}

/// Runs the cleanup triple on [branch]'s worktree, inside the repo lock.
///
/// Sequence: `git merge --abort` (best-effort; log + continue on failure),
/// `git reset --hard <preAttemptSha>`, `git clean -fd`.
///
/// Returns null on success. Returns an error string when reset or clean fails, or when no worktree has [branch] checked
/// out.
Future<String?> cleanupWorktreeForRetry({
  required String projectDir,
  required String branch,
  required String preAttemptSha,
}) {
  return _workflowGitRepoLock.acquire(_repoLockKey(projectDir), () async {
    return _cleanupWorktreeForRetryUnlocked(projectDir: projectDir, branch: branch, preAttemptSha: preAttemptSha);
  });
}

Future<String?> _cleanupWorktreeForRetryUnlocked({
  required String projectDir,
  required String branch,
  required String preAttemptSha,
}) async {
  final safeBranch = normalizeGitRefOperand(branch, label: 'workflow branch');
  final worktreePath = await _findWorktreePathForBranch(projectDir: projectDir, branch: safeBranch);
  if (worktreePath == null) return _noWorktreeToClean(safeBranch);

  // Best-effort: abort any in-progress merge; ignore failure.
  final abortResult = await runHostWorktreeGit(
    ['merge', '--abort'],
    projectDir: projectDir,
    worktreePath: worktreePath,
  );
  if (abortResult.exitCode != 0) {
    final detail = (abortResult.stderr as String).trim();
    if (detail.isNotEmpty && !detail.contains('There is no merge to abort') && !detail.contains('MERGE_HEAD')) {
      // Non-trivial abort failure; log but continue.
      stderr.writeln('[workflow-git] cleanup: merge --abort ignored: $detail');
    }
  }

  final resetResult = await runHostWorktreeGit(
    ['reset', '--hard', preAttemptSha],
    projectDir: projectDir,
    worktreePath: worktreePath,
  );
  if (resetResult.exitCode != 0) {
    final detail = (resetResult.stderr as String).trim();
    return 'cleanup failed: git reset --hard exit=${resetResult.exitCode} path=$worktreePath'
        '${detail.isEmpty ? '' : ': $detail'}';
  }

  final cleanResult = await runHostWorktreeGit(['clean', '-fd'], projectDir: projectDir, worktreePath: worktreePath);
  if (cleanResult.exitCode != 0) {
    final detail = (cleanResult.stderr as String).trim();
    return 'cleanup failed: git clean -fd exit=${cleanResult.exitCode} path=$worktreePath'
        '${detail.isEmpty ? '' : ': $detail'}';
  }

  return null;
}

String _noWorktreeToClean(String branch) => 'cleanup failed: no worktree has branch "$branch" checked out';

/// Returns the current HEAD SHA of [branch] via `git rev-parse`, or null on failure.
Future<String?> captureWorkflowBranchSha({required String projectDir, required String branch}) {
  return _workflowGitRepoLock.acquire(_repoLockKey(projectDir), () async {
    final safeBranch = normalizeGitRefOperand(branch, label: 'workflow branch');
    final result = await runGit(['rev-parse', safeBranch], workingDirectory: projectDir);
    if (result.exitCode != 0) return null;
    final sha = (result.stdout as String).trim();
    return sha.isNotEmpty ? sha : null;
  });
}

/// Result of [captureAndCleanWorktreeForRetry] — holds lock across SHA capture,
/// dirty check, and cleanup triple so no external mutation window exists.
final class CaptureAndCleanResult {
  final String? sha;
  final bool isDirty;
  final String? cleanupError;

  const new({required this.sha, required this.isDirty, this.cleanupError});
}

/// Under a single [_workflowGitRepoLock] scope:
///  1. Captures HEAD SHA of [branch] (returns null on failure).
///  2. Checks whether the worktree is dirty via `git status --porcelain`.
///  3. If dirty, runs the cleanup triple (merge-abort + reset + clean).
///
/// Returns a [CaptureAndCleanResult] with all three values.
Future<CaptureAndCleanResult> captureAndCleanWorktreeForRetry({
  required String projectDir,
  required String branch,
  String? preAttemptSha,
}) {
  return _workflowGitRepoLock.acquire(_repoLockKey(projectDir), () async {
    final safeBranch = normalizeGitRefOperand(branch, label: 'workflow branch');
    final worktreePath = await _findWorktreePathForBranch(projectDir: projectDir, branch: safeBranch);

    final revResult = await runGit(['rev-parse', safeBranch], workingDirectory: projectDir);
    final sha = revResult.exitCode == 0 ? (revResult.stdout as String).trim() : null;
    if (worktreePath == null) {
      return CaptureAndCleanResult(sha: sha, isDirty: false, cleanupError: _noWorktreeToClean(safeBranch));
    }

    final statusResult = await runHostWorktreeGit(
      ['status', '--porcelain', '--untracked-files=all'],
      projectDir: projectDir,
      worktreePath: worktreePath,
    );
    final isDirty = statusResult.exitCode == 0
        ? (statusResult.stdout as String).trim().isNotEmpty
        : true; // conservatively assume dirty on error

    if (!isDirty) return CaptureAndCleanResult(sha: sha?.isEmpty == true ? null : sha, isDirty: false);

    final effectiveSha = preAttemptSha ?? sha;
    if (effectiveSha == null || effectiveSha.isEmpty) {
      return CaptureAndCleanResult(
        sha: null,
        isDirty: true,
        cleanupError: 'cleanup failed: no SHA available for reset',
      );
    }

    final cleanupError = await _cleanupWorktreeForRetryUnlocked(
      projectDir: projectDir,
      branch: branch,
      preAttemptSha: effectiveSha,
    );
    return CaptureAndCleanResult(sha: sha?.isEmpty == true ? null : sha, isDirty: true, cleanupError: cleanupError);
  });
}

/// Holds [_workflowGitRepoLock] for the full duration of [body].
///
/// Used by the merge-resolve attempt loop to span one attempt's
/// `capture+clean → skill invocation → outcome read → promotion retry` chain
/// under a single lock so no concurrent sibling promotion can mutate the
/// integration branch mid-resolution.
///
/// Inner primitives in this file (e.g. [captureAndCleanWorktreeForRetry],
/// [promoteWorkflowBranchLocally]) that take the same lock continue to work
/// unchanged because [RepoLock] is reentrant within the same zone.
Future<T> runWorkflowGitResolverAttemptUnderLock<T>({required String projectDir, required Future<T> Function() body}) {
  return _workflowGitRepoLock.acquire(_repoLockKey(projectDir), body);
}

Future<WorkflowGitPromotionResult> promoteWorkflowBranchLocally({
  required String projectDir,
  required String runId,
  required String branch,
  required String integrationBranch,
  required String strategy,
  String? storyId,
  String? approvedCandidate,
}) {
  return _workflowGitRepoLock.acquire(_repoLockKey(projectDir), () async {
    return _promoteWorkflowBranchLocallyUnlocked(
      projectDir: projectDir,
      runId: runId,
      branch: branch,
      integrationBranch: integrationBranch,
      strategy: strategy,
      storyId: storyId,
      approvedCandidate: approvedCandidate,
    );
  });
}

Future<WorkflowGitPromotionResult> _promoteWorkflowBranchLocallyUnlocked({
  required String projectDir,
  required String runId,
  required String branch,
  required String integrationBranch,
  required String strategy,
  String? storyId,
  String? approvedCandidate,
}) async {
  final safeBranch = gitBranchName(branch);
  final safeIntegrationBranch = gitBranchName(integrationBranch);
  final String sourceRevision;
  final String baseRevision;
  try {
    final candidate = await _inspectCandidate(
      projectDir: projectDir,
      branch: safeBranch,
      baseRef: safeIntegrationBranch,
      operation: ['promote', strategy],
      sweepBase: true,
    );
    if (candidate.requiresApproval(approvedCandidate)) {
      return WorkflowGitPromotionHeld(
        candidate.protectedPaths,
        candidate: candidate.identity,
        destination: safeIntegrationBranch,
        worktreePath: candidate.source.worktree,
        destinationWorktreePath: candidate.base.worktree,
      );
    }
    sourceRevision = await _sweepCandidateTree(
      projectDir: projectDir,
      branch: safeBranch,
      candidate: candidate.source,
      commitMessage: 'chore(workflow): ${storyId ?? runId} changes',
    );
    // Sweep pending changes in the integration worktree too. In inline mode
    // the integration branch is checked out in the project root while
    // upstream artifact-producing steps run
    // there; anything they wrote that the artifact committer did not add
    // (intermediate files, STATE/LEARNINGS edits, untracked research docs)
    // would leave a dirty index/tree and fail MergeExecutor's pre-merge
    // invariant check with "Merge requires a clean index". Committing the
    // leftover state now folds it into the integration history instead of
    // silently aborting promotion. A `shared` worktree runs steps on the
    // integration branch itself, so the sweep above already covered it.
    baseRevision = safeBranch == safeIntegrationBranch
        ? sourceRevision
        : await _sweepCandidateTree(
            projectDir: projectDir,
            branch: safeIntegrationBranch,
            candidate: candidate.base,
            commitMessage: 'chore(workflow): ${storyId ?? runId} integration cleanup',
          );
  } catch (error) {
    return WorkflowGitPromotionError(error.toString());
  }

  try {
    final mergeResult = await _withIntegrationWorktree(
      projectDir: projectDir,
      branch: safeIntegrationBranch,
      action: (integrationWorktreeDir) async {
        final mergeExecutor = MergeExecutor(
          projectDir: projectDir,
          worktreePath: integrationWorktreeDir,
          defaultStrategy: strategy == 'merge' ? MergeStrategy.merge : MergeStrategy.squash,
        );
        return mergeExecutor.merge(
          branch: sourceRevision,
          baseRef: safeIntegrationBranch,
          taskId: storyId ?? runId,
          taskTitle: storyId == null ? 'workflow promotion' : 'promote $storyId',
          expectedBaseSha: baseRevision,
          strategy: strategy == 'merge' ? MergeStrategy.merge : MergeStrategy.squash,
        );
      },
    );

    return switch (mergeResult) {
      MergeSuccess(:final commitSha) => WorkflowGitPromotionSuccess(commitSha: commitSha),
      MergeConflict(:final conflictingFiles, :final details) => WorkflowGitPromotionConflict(
        conflictingFiles: conflictingFiles,
        details: details,
      ),
    };
  } catch (error) {
    return WorkflowGitPromotionError(error.toString());
  }
}

Future<T> _withIntegrationWorktree<T>({
  required String projectDir,
  required String branch,
  required Future<T> Function(String worktreePath) action,
}) async {
  final safeBranch = normalizeGitRefOperand(branch, label: 'workflow branch');
  final existingWorktree = await _findWorktreePathForBranch(projectDir: projectDir, branch: safeBranch);
  if (existingWorktree != null) {
    return action(existingWorktree);
  }

  final tempDir = Directory.systemTemp.createTempSync('dartclaw_workflow_integration_');
  final worktreePath = p.join(tempDir.path, 'worktree');
  final add = await runHostWorktreeGit(['worktree', 'add', worktreePath, safeBranch], projectDir: projectDir);
  if (add.exitCode != 0) {
    final stderr = (add.stderr as String).trim();
    final stdout = (add.stdout as String).trim();
    final detail = stderr.isNotEmpty ? stderr : stdout;
    try {
      tempDir.deleteSync(recursive: true);
    } on FileSystemException {
      // Best effort cleanup; the add failure is the actionable error.
    }
    throw StateError('Failed to create temporary workflow integration worktree for "$branch": $detail');
  }

  try {
    return await action(worktreePath);
  } finally {
    await runHostWorktreeGit(['worktree', 'remove', '--force', worktreePath], projectDir: projectDir);
    if (tempDir.existsSync()) {
      try {
        tempDir.deleteSync(recursive: true);
      } on FileSystemException {
        // Git worktree cleanup already ran; leftover temp dirs are non-fatal.
      }
    }
  }
}

/// A one-file commit [commitWorkflowFileOnBranch] made: its revision and its unified diff against the base.
typedef WorkflowFileCommit = ({String revision, String diff});

/// Commits [content] as the project-relative [path] on [branch], cut fresh from [baseRef], in a temporary worktree
/// under the repo lock, so [projectDir]'s HEAD, current branch and working tree stay as they were.
///
/// An existing [branch] is reset, so a retried commit starts again from [baseRef]. The diff applies with `git apply`
/// to [baseRef]. Throws [StateError], before writing anything, when a segment of [path] is a symlink, and when git
/// fails or [content] leaves the file unchanged.
Future<WorkflowFileCommit> commitWorkflowFileOnBranch({
  required String projectDir,
  required String branch,
  required String baseRef,
  required String path,
  required String content,
  required String commitMessage,
}) => _workflowGitRepoLock.acquire(_repoLockKey(projectDir), () async {
  final safeBranch = gitBranchName(branch);
  final safeBaseRef = normalizeGitRefOperand(baseRef, label: 'workflow base ref');
  final tempDir = Directory.systemTemp.createTempSync('dartclaw_workflow_file_commit_');
  final worktreePath = p.join(tempDir.path, 'worktree');
  try {
    await _readGit(projectDir, ['worktree', 'add', '--quiet', '-B', safeBranch, worktreePath, safeBaseRef]);
    try {
      // The base ref is project content, so a committed symlink on [path] would carry the write outside the worktree.
      var segmentPath = worktreePath;
      for (final segment in p.split(path)) {
        segmentPath = p.join(segmentPath, segment);
        final type = FileSystemEntity.typeSync(segmentPath, followLinks: false);
        if (type == FileSystemEntityType.notFound) break;
        if (type == FileSystemEntityType.link) {
          throw StateError('Refusing to write "$path": "${p.relative(segmentPath, from: worktreePath)}" is a symlink.');
        }
      }
      File(p.join(worktreePath, path))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(content);
      await _readGit(projectDir, ['add', '--', path], worktreePath: worktreePath);
      final commit = await runHostWorktreeGit(
        ['commit', '--quiet', '-m', commitMessage],
        projectDir: projectDir,
        worktreePath: worktreePath,
      );
      if (_isNothingToCommit(commit)) throw StateError('The proposed content of "$path" leaves it unchanged.');
      if (commit.exitCode != 0) throw StateError('git commit: ${_processFailureDetail(commit)}');
      final revision = await _readGit(projectDir, ['rev-parse', 'HEAD'], worktreePath: worktreePath);
      final diff = await _readGit(projectDir, ['diff', '--no-color', '--no-ext-diff', '$revision^', revision]);
      return (revision: revision, diff: '$diff\n');
    } finally {
      await runHostWorktreeGit(['worktree', 'remove', '--force', worktreePath], projectDir: projectDir);
    }
  } finally {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  }
});

/// Moves the local branch [baseRef] forward to [branch]'s result, without pushing.
///
/// Commits [branch]'s pending worktree changes first, so every outcome leaves the whole result committed on [branch];
/// throws when that commit fails. A [baseRef] that already contains the result holds it, and stays as it is. Otherwise
/// keeps the result on [branch], with the reason, without [moveBase], when [baseRef] is no local branch, when the result
/// does not contain its tip, when the result changes an execution surface (a person has to review it), and when
/// uncommitted changes in the checkout that holds [baseRef] conflict with it.
Future<WorkflowGitLandingResult> landWorkflowBranch({
  required String projectDir,
  required String branch,
  required String baseRef,
  bool moveBase = true,
}) => _workflowGitRepoLock.acquire(_repoLockKey(projectDir), () async {
  final safeBranch = gitBranchName(branch);
  final result = await _sweepCandidateTree(
    projectDir: projectDir,
    branch: safeBranch,
    candidate: await _captureTree(projectDir, safeBranch),
    commitMessage: 'workflow: commit pending changes',
  );
  final base = baseRef.trim();
  if (base.isEmpty) return const .kept('the run records no base branch to move forward');
  try {
    final baseBranch = gitBranchName(base);
    if (!await workflowLocalRefExists(projectDir, 'refs/heads/$baseBranch')) {
      return .kept('"$base" is not a local branch');
    }
    final baseRevision = await _resolveCommit(projectDir, 'refs/heads/$baseBranch');
    Future<bool> contains(String revision, {required String ancestor}) async =>
        (await runGit(['merge-base', '--is-ancestor', ancestor, revision], workingDirectory: projectDir)).exitCode == 0;
    if (await contains(baseRevision, ancestor: result)) return const .landed();
    if (!moveBase) {
      return .kept('the run worked on a branch of its own, because "$base" was checked out elsewhere');
    }
    final surfacePaths = await executionSurfacePaths(projectDir: projectDir, baseRef: baseRevision, branch: result);
    if (surfacePaths.isNotEmpty) {
      return .kept(
        'the result changes ${surfacePaths.join(', ')}, which can run code on this machine; review it before merging '
        'it into "$base"',
      );
    }
    if (!await contains(result, ancestor: baseRevision)) return .kept('"$base" has commits the result lacks');

    final checkout = await _findWorktreePathForBranch(projectDir: projectDir, branch: baseBranch);
    // By default a merge replaces a file the user ignores, and merge.autoStash stashes a conflicting edit. Both must
    // refuse instead. A fetch, unlike update-ref, also refuses a base that a checkout is rebasing or bisecting: aborting
    // the rebase would move the base back off a result whose branch is gone by then.
    final moved = checkout == null
        ? await runHostWorktreeGit([
            'fetch',
            '--no-tags',
            '--no-prune',
            '--no-write-fetch-head',
            '--no-recurse-submodules',
            '--no-auto-maintenance',
            '.',
            '$result:refs/heads/$baseBranch',
          ], projectDir: projectDir)
        : await runHostWorktreeGit(
            ['merge', '--ff-only', '--no-autostash', '--no-overwrite-ignore', result],
            projectDir: projectDir,
            worktreePath: checkout,
          );
    if (moved.exitCode == 0) return const .landed();
    return .kept('Git could not move "$base" forward: ${_processFailureDetail(moved)}');
  } catch (error) {
    return .kept('"$base" could not be moved forward: $error');
  }
});

/// Whether [branch] of [projectDir] holds a commit that none of [refs] contains. A ref that does not resolve contains
/// nothing.
Future<bool> workflowBranchHoldsOtherCommits({
  required String projectDir,
  required String branch,
  required Iterable<String> refs,
}) async {
  final revisions = <String>[];
  for (final ref in refs) {
    final resolved = await runGit([
      'rev-parse',
      '--verify',
      '--quiet',
      '--end-of-options',
      '$ref^{commit}',
    ], workingDirectory: projectDir);
    if (resolved.exitCode == 0) revisions.add((resolved.stdout as String).trim());
  }
  final missing = await _readGit(projectDir, [
    'rev-list',
    '--max-count=1',
    'refs/heads/$branch',
    '--not',
    ...revisions,
    '--',
  ]);
  return missing.isNotEmpty;
}

/// Deletes the local [branch] of [projectDir] under the repo lock; a branch that is already gone is not an error.
Future<void> deleteWorkflowLocalBranch({required String projectDir, required String branch}) =>
    _workflowGitRepoLock.acquire(_repoLockKey(projectDir), () async {
      final safeBranch = gitBranchName(branch);
      if (!await workflowLocalRefExists(projectDir, 'refs/heads/$safeBranch')) return;
      await _readGit(projectDir, ['branch', '--delete', '--force', safeBranch]);
    });

/// Pushes [branch] to [remote], which must hold [pullRequestBase]: the candidate is reviewed against that branch.
///
/// With a [handoff], publish sends its prepared commit and binds approval to the handoff's digest, and the handoff
/// must name [pullRequestBase] too. [onPushed] receives the push URL the approval covered once the push to it succeeded.
Future<WorkflowGitPublishResult> publishWorkflowBranchLocally({
  required String projectDir,
  required String branch,
  required String pullRequestBase,
  String? approvedCandidate,
  WorkflowPullRequestHandoff? handoff,
  void Function(String destination)? onPushed,
  String remote = 'origin',
}) {
  return _workflowGitRepoLock.acquire(_repoLockKey(projectDir), () async {
    final safeBranch = gitBranchName(branch);
    final safeRemote = normalizeGitRefOperand(remote, label: 'workflow remote');
    final String? destination;
    try {
      destination = await resolveWorkflowPushDestination(workingDirectory: projectDir, remote: safeRemote);
    } catch (error) {
      return _publishFailure(safeBranch, safeRemote, 'Failed to inspect execution surface: $error');
    }
    return _publishWorkflowBranchUnlocked(
      projectDir: projectDir,
      branch: safeBranch,
      pullRequestBase: pullRequestBase,
      remote: safeRemote,
      destination: destination,
      approvedCandidate: approvedCandidate,
      handoff: handoff,
      pushBranch: (revision) async {
        final reviewedDestination = destination;
        if (reviewedDestination == null) return PushError('Remote "$safeRemote" has no push URL.');
        try {
          final current = await resolveWorkflowPushDestination(workingDirectory: projectDir, remote: safeRemote);
          if (current != reviewedDestination) return PushError('Remote "$safeRemote" changed after review.');
        } catch (error) {
          return const PushError('Failed to verify the reviewed push URL.');
        }
        final push = await runGit(
          pinnedBranchPushArguments(remote: safeRemote, branch: safeBranch, revision: revision),
          workingDirectory: projectDir,
        );
        if (push.exitCode != 0) {
          return PushError(redactGitDestination(_processFailureDetail(push), reviewedDestination));
        }
        onPushed?.call(reviewedDestination);
        return const PushSuccess();
      },
      fetchPullRequestBase: () =>
          _fetchRemoteTrackingRef(projectDir: projectDir, branch: pullRequestBase, remote: safeRemote),
      fetchRemoteTrackingRef: () =>
          _fetchRemoteTrackingRef(projectDir: projectDir, branch: safeBranch, remote: safeRemote),
    );
  });
}

WorkflowGitPublishResult _publishFailure(String branch, String remote, String error) => WorkflowGitPublishResult(
  status: WorkflowPublishStatus.failed,
  branch: branch,
  remote: remote,
  prUrl: '',
  error: error,
);

typedef WorkflowBranchPush = Future<PushResult> Function(String revision);
typedef WorkflowRemoteTrackingRefFetch = Future<ProcessResult> Function();

/// [handoff] and [pullRequestBase] bind publish as in [publishWorkflowBranchLocally]. [fetchPullRequestBase] asks the
/// remote for that base and leaves its revision in the base's remote-tracking ref.
Future<WorkflowGitPublishResult> publishWorkflowBranchWithRemotePush({
  required String projectDir,
  required String branch,
  required String pullRequestBase,
  String? approvedCandidate,
  WorkflowPullRequestHandoff? handoff,
  String? destination,
  required WorkflowBranchPush pushBranch,
  required WorkflowRemoteTrackingRefFetch fetchPullRequestBase,
  WorkflowRemoteTrackingRefFetch? fetchRemoteTrackingRef,
  String remote = 'origin',
}) {
  return _workflowGitRepoLock.acquire(_repoLockKey(projectDir), () async {
    return _publishWorkflowBranchUnlocked(
      projectDir: projectDir,
      branch: gitBranchName(branch),
      pullRequestBase: pullRequestBase,
      approvedCandidate: approvedCandidate,
      handoff: handoff,
      destination: destination,
      remote: normalizeGitRefOperand(remote, label: 'workflow remote'),
      pushBranch: pushBranch,
      fetchPullRequestBase: fetchPullRequestBase,
      fetchRemoteTrackingRef: fetchRemoteTrackingRef,
    );
  });
}

Future<WorkflowGitPublishResult> _publishWorkflowBranchUnlocked({
  required String projectDir,
  required String branch,
  required String pullRequestBase,
  required String? approvedCandidate,
  required WorkflowPullRequestHandoff? handoff,
  required String? destination,
  required String remote,
  required WorkflowBranchPush pushBranch,
  required WorkflowRemoteTrackingRefFetch fetchPullRequestBase,
  required WorkflowRemoteTrackingRefFetch? fetchRemoteTrackingRef,
}) async {
  if (handoff != null && handoff.base != pullRequestBase) {
    return _publishFailure(
      branch,
      remote,
      'The pull-request handoff names base "${handoff.base}", but the run\'s pull-request base is "$pullRequestBase"; '
      'regenerate the handoff for that base.',
    );
  }
  final _WorkflowGitCandidate candidate;
  final baseRef = 'refs/remotes/$remote/$pullRequestBase';
  try {
    final fetch = await fetchPullRequestBase();
    if (fetch.exitCode != 0) {
      final detail = _processFailureDetail(fetch);
      return _publishFailure(
        branch,
        remote,
        'Could not fetch the pull-request base "$pullRequestBase" from remote "$remote": '
        '${destination == null ? detail : redactGitDestination(detail, destination)}',
      );
    }
    candidate = await _inspectCandidate(
      projectDir: projectDir,
      branch: branch,
      baseRef: baseRef,
      operation: ['publish', remote, destination, ?handoff?.digest],
    );
    if (handoff != null &&
        (candidate.source.revision != handoff.headSha ||
            candidate.source.tree != await _readGit(projectDir, ['rev-parse', '${handoff.headSha}^{tree}']))) {
      return _publishFailure(
        branch,
        remote,
        'Workflow branch "$branch" differs from the prepared commit; regenerate the pull-request handoff.',
      );
    }
  } catch (error) {
    return _publishFailure(branch, remote, 'Failed to inspect execution surface: $error');
  }
  if (candidate.requiresApproval(approvedCandidate)) {
    return WorkflowGitPublishResult(
      status: WorkflowPublishStatus.held,
      branch: branch,
      remote: remote,
      prUrl: '',
      heldPaths: candidate.protectedPaths,
      heldCandidate: candidate.identity,
      heldDestination: '$remote/$branch',
      heldWorktreePath: candidate.source.worktree,
    );
  }
  final String revision;
  try {
    revision =
        handoff?.headSha ??
        await _sweepCandidateTree(
          projectDir: projectDir,
          branch: branch,
          candidate: candidate.source,
          commitMessage: 'workflow: prepare publish',
        );
    if (await _resolveCommit(projectDir, baseRef) != candidate.base.revision) {
      throw StateError(
        'Pull-request base "$pullRequestBase" changed after inspection. Retry to review its current changes.',
      );
    }
  } catch (error) {
    return _publishFailure(branch, remote, 'Failed to commit pending worktree changes before publish: $error');
  }

  switch (await pushBranch(revision)) {
    case PushSuccess():
      break;
    case PushAuthFailure(:final details):
      return _publishFailure(branch, remote, 'Authentication failed: $details');
    case PushRejected(:final reason):
      return _publishFailure(branch, remote, 'Remote rejected push: $reason');
    case PushError(:final message):
      return _publishFailure(branch, remote, 'Push failed: $message');
  }

  if (fetchRemoteTrackingRef != null) {
    final fetch = await fetchRemoteTrackingRef();
    if (fetch.exitCode != 0) {
      final detail = _processFailureDetail(fetch);
      return _publishFailure(
        branch,
        remote,
        'Failed to refresh remote-tracking ref: ${destination == null ? detail : redactGitDestination(detail, destination)}',
      );
    }
    try {
      if (await _resolveCommit(projectDir, 'refs/remotes/$remote/$branch') != revision) {
        return _publishFailure(
          branch,
          remote,
          'Remote-tracking ref refs/remotes/$remote/$branch differs from the pushed revision.',
        );
      }
    } catch (error) {
      return _publishFailure(
        branch,
        remote,
        'Push reported success but refs/remotes/$remote/$branch is unavailable locally: $error',
      );
    }
  }

  return WorkflowGitPublishResult(status: WorkflowPublishStatus.success, branch: branch, remote: remote, prUrl: '');
}

Future<ProcessResult> _fetchRemoteTrackingRef({
  required String projectDir,
  required String branch,
  required String remote,
}) {
  final safeBranch = normalizeGitRefOperand(branch, label: 'workflow branch');
  final remoteRef = '+refs/heads/$safeBranch:refs/remotes/$remote/$safeBranch';
  return runHostWorktreeGit(['fetch', '--no-tags', remote, remoteRef], projectDir: projectDir);
}

Future<String?> _findWorktreePathForBranch({required String projectDir, required String branch}) async =>
    (await _listWorktrees(projectDir)).where((worktree) => worktree.branch == branch).firstOrNull?.path;

/// The checkouts [projectDir]'s repository records, each with the local branch checked out there, if any.
Future<List<({String path, String? branch})>> _listWorktrees(String projectDir) async {
  final result = await runGit(['worktree', 'list', '--porcelain', '-z'], workingDirectory: projectDir);
  if (result.exitCode != 0) {
    final stderr = (result.stderr as String).trim();
    throw StateError('Failed to list git worktrees in "$projectDir": $stderr');
  }

  const branchPrefix = 'branch refs/heads/';
  final worktrees = <({String path, String? branch})>[];
  for (final line in (result.stdout as String).split('\u0000')) {
    if (line.startsWith('worktree ')) {
      worktrees.add((path: line.substring('worktree '.length), branch: null));
    } else if (line.startsWith(branchPrefix)) {
      worktrees.last = (path: worktrees.last.path, branch: line.substring(branchPrefix.length));
    }
  }
  return worktrees;
}

bool _isNothingToCommit(ProcessResult result) {
  final output = '${result.stdout}\n${result.stderr}'.toLowerCase();
  return output.contains('nothing to commit') || output.contains('working tree clean');
}
