part of 'service_wiring.dart';

/// The repository a workflow run's git operations address.
///
/// A run that resolves a project addresses that project's checkout. A run that
/// resolves none — only possible in the zero-server lane, which tolerates an
/// absent or `_local` project id — addresses the repository the lane was
/// invoked in.
Future<String> _resolveWorkflowProjectDir(
  ProjectService projectService,
  String? projectId, {
  required String? localFallbackDir,
}) async {
  final trimmed = projectId?.trim();
  if (trimmed == null || trimmed.isEmpty || trimmed == _localProjectId) {
    return localFallbackDir ?? (throw StateError('Workflow run resolved no project and this runtime has no local one'));
  }
  final project = await projectService.get(trimmed);
  if (project == null) {
    throw StateError('Project "$trimmed" not found');
  }
  return project.localPath;
}

const _localProjectId = '_local';

bool _isLocalProjectId(String? projectId) {
  final trimmed = projectId?.trim();
  return trimmed == null || trimmed.isEmpty || trimmed == _localProjectId;
}

Future<String?> _resolveSymbolicHeadBranch(String workingDirectory) async {
  try {
    final result = await runWorkflowGitCommand([
      'symbolic-ref',
      '--quiet',
      '--short',
      'HEAD',
    ], workingDirectory: workingDirectory);
    if (result.exitCode != 0) return null;
    final stdout = (result.stdout as String).trim();
    return stdout.isEmpty ? null : stdout;
  } catch (_) {
    return null; // git not available or repo absent — caller treats null as unknown.
  }
}

/// Removes a finished run's worktrees and branches, restoring the checkout
/// before deleting a branch it is standing on.
///
/// Only a branch of the run's own is deleted, locally or, for one of [remoteBranchesToDelete], on `origin`.
/// A local branch is deleted only when nothing would be lost: every commit on it is on [run]'s Project Base Branch
/// (or its `origin` counterpart), or on the branch a completed [run]'s publish pushed. Any other is kept, whatever
/// the run's outcome. [restoreFromKeptBranch] moves a checkout the run left standing on a kept branch back to the
/// base; only the run's own end does that, since later the user may have checked the branch out.
///
/// A failed run keeps worktrees with uncommitted changes. A server retry also needs its recorded worktrees and
/// integration branch because it validates every binding and reuses the confirmed branch initialization.
/// The branch checked out in a kept one stays too, whatever it holds.
///
/// Tolerant of a `ProcessException` throughout: teardown runs while the
/// operator may already have moved or removed the repository, and a cleanup
/// failure must not become the run's outcome.
Future<void> _runWorkflowGitCleanupPlan(
  WorkflowGitCleanupPlan cleanupPlan, {
  required WorkflowRun? run,
  Set<String> remoteBranchesToDelete = const {},
  bool restoreFromKeptBranch = false,
  bool keepForRetry = false,
}) async {
  final cleanupLog = _cleanupLog;
  final projectDir = cleanupPlan.projectDir;
  final base = _recordedBase(run);
  // The base is never the run's to delete, not even when a worktree was attached to it.
  final ownBranches = cleanupPlan.branches.difference({base});
  for (final branch in remoteBranchesToDelete.intersection(ownBranches)) {
    final result = await _runCleanupGit(
      ['push', 'origin', '--delete', branch],
      workingDirectory: projectDir,
      cleanupLog: cleanupLog,
      failureMessage: 'Remote workflow branch cleanup for "$branch"',
    );
    if (result == null) continue;
    final detail = result.exitCode == 0 ? 'succeeded' : 'failed: ${(result.stderr as String).trim()}';
    cleanupLog.info('Remote workflow branch cleanup for "$branch" $detail');
  }
  final keptWorktrees = await cleanupPlan.keptWorktrees(run, keepForRetry: keepForRetry);
  for (final worktreePath in cleanupPlan.worktreePaths) {
    if (keptWorktrees[worktreePath] case final reason?) {
      cleanupLog.info('Kept workflow worktree "$worktreePath": $reason');
      continue;
    }
    final result = await _runCleanupGit(
      ['worktree', 'remove', '--force', worktreePath],
      workingDirectory: projectDir,
      cleanupLog: cleanupLog,
      failureMessage: 'Workflow worktree cleanup for "$worktreePath"',
    );
    if (result == null) continue;
    // The teardown sweep revisits runs whose own cleanup already removed the worktree.
    if (result.exitCode != 0 && Directory(worktreePath).existsSync()) {
      cleanupLog.warning('Workflow worktree cleanup for "$worktreePath" failed: ${workflowGitFailureDetail(result)}');
    }
  }
  // The plan names both integration branches whether or not the run created them, and the teardown sweep revisits
  // runs an earlier cleanup already finished, so only a branch that exists is deleted.
  final localBranches = <String>{
    for (final branch in ownBranches)
      if (await _localBranchExists(projectDir, branch)) branch,
  };
  final deliveredRefs = await _deliveredWorkflowRefs(run, base, projectDir: projectDir, branches: cleanupPlan.branches);
  final heldBranches = await _branchesOfKeptWorktrees(cleanupPlan, keptWorktrees.keys);
  final integrationBranch = keepForRetry && run != null ? workflowIntegrationBranch(run) : null;
  final deletable = <String>{};
  for (final branch in localBranches) {
    if (branch == integrationBranch) {
      cleanupLog.info('Kept workflow branch "$branch" for retry');
    } else if (heldBranches.contains(branch)) {
      cleanupLog.info('Kept workflow branch "$branch": it is checked out in a kept worktree');
    } else if (await _holdsUndeliveredCommits(projectDir, branch, deliveredRefs)) {
      cleanupLog.info(
        'Kept workflow branch "$branch": it holds commits that are not on ${base.isEmpty ? 'the base branch' : '"$base"'} '
        'and that no completed publish pushed',
      );
    } else {
      deletable.add(branch);
    }
  }
  final leaving = restoreFromKeptBranch ? localBranches : deletable;
  if (leaving.isNotEmpty) {
    final restoreError = await restoreCheckoutBeforeWorkflowBranchDeletion(
      projectDir: projectDir,
      workflowBranches: leaving,
      restoreRef: base,
    );
    if (restoreError != null) {
      cleanupLog.warning(restoreError);
    }
  }
  for (final branch in deletable) {
    final result = await _runCleanupGit(
      ['branch', '--delete', '--force', branch],
      workingDirectory: projectDir,
      cleanupLog: cleanupLog,
      failureMessage: 'Local workflow branch cleanup for "$branch"',
    );
    if (result == null) continue;
    if (result.exitCode != 0) {
      cleanupLog.warning('Local workflow branch cleanup for "$branch" failed: ${workflowGitFailureDetail(result)}');
    }
  }
}

final _cleanupLog = Logger('DartclawRuntime');

/// The Project Base Branch [run] recorded, or empty when it names none.
String _recordedBase(WorkflowRun? run) {
  final recorded = run?.variablesJson['BRANCH']?.trim() ?? '';
  // `HEAD` names whatever the checkout stands on by now, not the base the run started from.
  return recorded == 'HEAD' ? '' : recorded;
}

/// Whether [_runWorkflowGitCleanupPlan] would keep [branch] for its commits.
Future<bool> _workflowBranchHoldsUndeliveredWork(WorkflowGitCleanupPlan plan, WorkflowRun? run, String branch) async =>
    _holdsUndeliveredCommits(
      plan.projectDir,
      branch,
      await _deliveredWorkflowRefs(run, _recordedBase(run), projectDir: plan.projectDir, branches: plan.branches),
    );

/// The refs that keep a deleted branch's commits: [run]'s base with its `origin` counterpart, and the branch its
/// publish pushed when it completed.
///
/// Without a named base the branch the checkout stands on stands in, unless it is one of [branches] itself.
Future<List<String>> _deliveredWorkflowRefs(
  WorkflowRun? run,
  String base, {
  required String projectDir,
  required Set<String> branches,
}) async {
  final context = run?.contextJson['data'];
  final pushed = run?.status == WorkflowRunStatus.completed && context is Map && context['publish.status'] == 'success'
      ? context['publish.branch']
      : null;
  return [
    if (base.isNotEmpty) ...[
      'refs/heads/$base',
      'refs/remotes/origin/$base',
      base,
    ] else if (await _resolveSymbolicHeadBranch(projectDir) case final head? when !branches.contains(head))
      'refs/heads/$head',
    if (pushed is String && pushed.isNotEmpty) 'refs/remotes/origin/$pushed',
  ];
}

Future<Set<String>> _branchesOfKeptWorktrees(WorkflowGitCleanupPlan plan, Iterable<String> keptWorktrees) async {
  if (keptWorktrees.isEmpty) return const {};
  try {
    return await plan.branchesCheckedOutIn(keptWorktrees);
  } catch (error) {
    // Which branches they hold is unknown, so none is deleted.
    _cleanupLog.warning('Could not list the branches of kept workflow worktrees: $error');
    return plan.branches;
  }
}

Future<bool> _holdsUndeliveredCommits(String projectDir, String branch, List<String> deliveredRefs) async {
  try {
    return await workflowBranchHoldsOtherCommits(projectDir: projectDir, branch: branch, refs: deliveredRefs);
  } catch (error) {
    // A branch that cannot be compared is kept: losing work is worse than leaving a branch behind.
    _cleanupLog.warning('Could not compare workflow branch "$branch" with what was delivered: $error');
    return true;
  }
}

Future<bool> _localBranchExists(String projectDir, String branch) async {
  try {
    final result = await runWorkflowGitCommand([
      'show-ref',
      '--verify',
      '--quiet',
      'refs/heads/$branch',
    ], workingDirectory: projectDir);
    return result.exitCode == 0;
  } on ProcessException {
    return false;
  }
}

Future<ProcessResult?> _runCleanupGit(
  List<String> args, {
  required String workingDirectory,
  required Logger cleanupLog,
  required String failureMessage,
}) async {
  try {
    return await runWorkflowGitCommand(args, workingDirectory: workingDirectory);
  } on ProcessException catch (error) {
    cleanupLog.warning('$failureMessage failed: ${error.message}');
    return null;
  }
}

/// Cleans up the workflow git state this process still tracks at teardown.
///
/// The zero-server lane owns the repository it was invoked in for the life of
/// the process, so a run that reached a terminal status must leave no workflow
/// worktree or branch behind but those that hold undelivered work, and the checkout must be restored before a branch
/// it is standing on is deleted. A run that is *not* terminal is left alone —
/// its worktrees and branches are what `workflow resume` picks back up, and
/// neither is a run whose workflow sets `gitStrategy.cleanup.enabled: false`.
Future<void> cleanupTrackedWorkflowGit({
  required TaskService taskService,
  required WorkflowService workflowService,
  required ProjectService projectService,
  required String localFallbackDir,
}) async {
  final workflowTasks = (await taskService.list()).where((task) => task.workflowRunId != null).toList();
  if (workflowTasks.isEmpty) return;

  final runIds = workflowTasks.map((task) => task.workflowRunId).whereType<String>().toSet();
  for (final runId in runIds) {
    final run = await workflowService.get(runId);
    if (run != null && (!run.status.terminal || !workflowCleanupEnabledForRun(run, _cleanupLog))) continue;
    final runTasks = workflowTasks.where((task) => task.workflowRunId == runId).toList();
    final localTasks = runTasks.where((task) => _isLocalProjectId(task.projectId)).toList();
    if (localTasks.isNotEmpty) {
      await _runWorkflowGitCleanupPlan(
        buildWorkflowCleanupPlan(runId, localTasks, projectDir: localFallbackDir),
        run: run,
      );
    }
    final projectIds = runTasks
        .map((task) => task.projectId?.trim())
        .whereType<String>()
        .where((id) => id.isNotEmpty && id != _localProjectId)
        .toSet();
    for (final projectId in projectIds) {
      final projectDir = await _resolveWorkflowProjectDir(
        projectService,
        projectId,
        localFallbackDir: localFallbackDir,
      );
      await _runWorkflowGitCleanupPlan(
        buildWorkflowCleanupPlan(
          runId,
          runTasks.where((task) => task.projectId?.trim() == projectId).toList(),
          projectDir: projectDir,
        ),
        run: run,
      );
    }
  }
}
