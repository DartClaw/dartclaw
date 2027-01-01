import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowGitException, WorkflowGitMergeStrategy, WorkflowGitPort;
import 'package:logging/logging.dart';

import 'worktree_manager.dart';
import 'workflow_git_port_process.dart';

/// Selects how a worktree's commits are integrated into the target branch.
enum MergeStrategy { squash, merge }

/// Represents the outcome of a worktree merge attempt.
sealed class MergeResult {
  const new();
}

/// Records a successful merge along with the resulting commit metadata.
class MergeSuccess extends MergeResult {
  final String commitSha;
  final String commitMessage;

  const new({required this.commitSha, required this.commitMessage});
}

/// Records a merge that aborted due to conflicts.
class MergeConflict extends MergeResult {
  final List<String> conflictingFiles;
  final String details;

  const new({required this.conflictingFiles, required this.details});

  Map<String, dynamic> toJson() => {'conflictingFiles': conflictingFiles, 'details': details};
}

/// Names the specific pre-merge repository invariant that was violated.
sealed class PreMergeInvariantReason {
  const new();
}

/// Indicates the index already had modified entries before the merge.
final class UncleanIndex extends PreMergeInvariantReason {
  final List<String> modified;

  const new({required this.modified});
}

/// Indicates untracked files, ignored ones included, sit where the merge or the
/// checkout of its target would write.
final class UntrackedOverlap extends PreMergeInvariantReason {
  final List<String> paths;

  const new({required this.paths});
}

/// Indicates the merge target's commit SHA does not match the expected base.
final class TargetShaMismatch extends PreMergeInvariantReason {
  final String expected;
  final String actual;

  const new({required this.expected, required this.actual});
}

/// Indicates Git refused the checkout, the merge or its commit without a content conflict.
final class RefusedByGit extends PreMergeInvariantReason {
  const new();
}

/// Thrown when the merge cannot run in the repository's current state. Nothing
/// has landed on the target branch.
class PreMergeInvariantException extends WorktreeException implements Exception {
  final PreMergeInvariantReason reason;
  final String detail;

  const new({required this.reason, required this.detail, super.gitStderr, super.exitCode}) : super(detail);
}

/// Handles merging a worktree branch onto the base branch.
///
/// Supports squash-merge (default) and merge-commit strategies.
/// Refuses to run while a tracked file has uncommitted changes or an untracked
/// file is in the way, so it never moves, overwrites or removes a user's file.
///
/// It merges in [worktreePath] when given, a checkout of [projectDir]'s
/// repository, else in [projectDir] itself. A null [projectDir] is a runtime
/// with no local repository: [merge] then throws [NoLocalRepositoryException]
/// before any Git runs.
class MergeExecutor {
  static final _log = Logger('MergeExecutor');

  final String? _repositoryDir;
  final String? _checkoutDir;
  final MergeStrategy _defaultStrategy;
  final WorkflowGitPort _gitPort;

  new({
    required String? projectDir,
    String? worktreePath,
    MergeStrategy defaultStrategy = MergeStrategy.squash,
    WorkflowGitPort? gitPort,
  }) : _repositoryDir = projectDir,
       _checkoutDir = worktreePath,
       _defaultStrategy = defaultStrategy,
       _gitPort = gitPort ?? WorkflowGitPortProcess();

  /// The repository this executor merges into, or `null` when the runtime has
  /// no local repository.
  String? get projectDir => _repositoryDir;

  String get _projectDir => _repositoryDir ?? (throw const NoLocalRepositoryException());
  String get _worktreePath => _checkoutDir ?? _projectDir;

  /// Merges [branch] onto [baseRef] using the configured strategy.
  ///
  /// On conflict, aborts the merge and returns [MergeConflict].
  /// Always restores the original branch.
  /// Throws [PreMergeInvariantException] when the merge cannot run.
  /// Throws [NoLocalRepositoryException] when this executor has no repository.
  Future<MergeResult> merge({
    required String branch,
    required String baseRef,
    required String taskId,
    required String taskTitle,
    String? expectedBaseSha,
    MergeStrategy? strategy,
  }) async {
    final effectiveStrategy = strategy ?? _defaultStrategy;
    final commitMessage = 'task($taskId): $taskTitle';
    await _assertPreMergeInvariants(baseRef: baseRef, expectedBaseSha: expectedBaseSha);

    // 1. Record current HEAD and branch
    final originalHead = await _revParse('HEAD', failureMessage: 'Failed to record current HEAD');

    final originalBranch = await _wrapGit(
      'Failed to record current branch',
      () => _gitPort.currentBranch(_worktreePath, projectDir: _projectDir),
    );
    final isDetached = originalBranch == 'HEAD';

    await _assertNoUntrackedOverlap(branch: branch, baseRef: baseRef);

    // 2. Checkout base ref
    try {
      await _gitPort.checkout(_worktreePath, baseRef, projectDir: _projectDir);
    } on WorkflowGitException catch (e) {
      throw _refusedByGit('Git refused to check out $baseRef', e);
    }

    try {
      // 3. Merge
      await _assertExpectedBase(ref: 'HEAD', expectedBaseSha: expectedBaseSha);
      MergeResult result;
      if (effectiveStrategy == MergeStrategy.squash) {
        result = await _squashMerge(branch, commitMessage);
      } else {
        result = await _mergeMerge(branch, commitMessage);
      }

      if (result is MergeSuccess) {
        _log.info(
          'Merged branch $branch onto $baseRef '
          '(strategy: ${effectiveStrategy.name}, sha: ${result.commitSha})',
        );
      } else if (result is MergeConflict) {
        _log.warning(
          'Merge conflict on branch $branch: '
          '${result.conflictingFiles.length} conflicting file(s)',
        );
      }

      return result;
    } finally {
      // 4. Restore original branch/HEAD
      if (isDetached) {
        await _gitPort.checkout(_worktreePath, originalHead, projectDir: _projectDir);
      } else {
        await _gitPort.checkout(_worktreePath, originalBranch, projectDir: _projectDir);
      }
    }
  }

  Future<MergeResult> _squashMerge(String branch, String commitMessage) async {
    try {
      await _gitPort.merge(
        _worktreePath,
        projectDir: _projectDir,
        ref: branch,
        strategy: WorkflowGitMergeStrategy.squash,
      );
    } on WorkflowGitException catch (e) {
      return _handleConflict(e, strategy: MergeStrategy.squash);
    }

    // Commit the squashed changes
    try {
      final commit = await _gitPort.commit(_worktreePath, projectDir: _projectDir, message: commitMessage);
      return MergeSuccess(commitSha: commit.sha, commitMessage: commitMessage);
    } on WorkflowGitException catch (e) {
      if (e.stdout.contains('nothing to commit')) {
        final sha = await _revParse('HEAD', failureMessage: 'Failed to record empty merge HEAD');
        return MergeSuccess(commitSha: sha, commitMessage: commitMessage);
      }
      await _restoreAfterConflict(MergeStrategy.squash);
      throw _refusedByGit('Git refused to commit the merge', e);
    }
  }

  Future<MergeResult> _mergeMerge(String branch, String commitMessage) async {
    try {
      await _gitPort.merge(
        _worktreePath,
        projectDir: _projectDir,
        ref: branch,
        strategy: WorkflowGitMergeStrategy.merge,
        message: commitMessage,
      );
    } on WorkflowGitException catch (e) {
      return _handleConflict(e, strategy: MergeStrategy.merge);
    }

    final sha = await _revParse('HEAD', failureMessage: 'Failed to record merge HEAD');
    return MergeSuccess(commitSha: sha, commitMessage: commitMessage);
  }

  Future<MergeConflict> _handleConflict(WorkflowGitException mergeError, {required MergeStrategy strategy}) async {
    // Get conflicting files
    final conflictingFiles = await _gitPort.diffNameOnly(_worktreePath, projectDir: _projectDir, diffFilter: 'U');

    if (conflictingFiles.isEmpty) {
      // A refused squash has touched nothing, and a hard reset would discard edits saved since the status check.
      if (strategy == MergeStrategy.merge) await _restoreAfterConflict(strategy);
      throw _refusedByGit('Git refused the merge', mergeError);
    }

    final details = mergeError.stderr.isNotEmpty ? mergeError.stderr : mergeError.stdout;

    await _restoreAfterConflict(strategy);

    return MergeConflict(conflictingFiles: conflictingFiles, details: details.trim());
  }

  /// Restores the repository to a usable state after a failed merge attempt.
  ///
  /// Squash merges reset to `HEAD`; merge-commit flows abort the in-progress
  /// merge. Both branches log and continue on cleanup failure so the original
  /// conflict or refusal can still propagate to the caller.
  Future<void> _restoreAfterConflict(MergeStrategy strategy) async {
    if (strategy == MergeStrategy.squash) {
      try {
        await _gitPort.resetHard(_worktreePath, 'HEAD', projectDir: _projectDir);
      } on WorkflowGitException catch (e) {
        _log.warning('Failed to restore repo after squash conflict: ${e.stderr}');
      }
      return;
    }

    try {
      await _gitPort.mergeAbort(_worktreePath, projectDir: _projectDir);
    } on WorkflowGitException catch (e) {
      _log.warning('Failed to abort merge conflict cleanly: ${e.stderr}');
    }
  }

  Future<void> _assertPreMergeInvariants({required String baseRef, String? expectedBaseSha}) async {
    final status = await _wrapGit(
      'Failed to verify merge precondition: repository index state is unknown',
      () => _gitPort.status(_worktreePath, projectDir: _projectDir),
    );
    if (!status.indexClean) {
      throw PreMergeInvariantException(
        reason: UncleanIndex(modified: status.modified),
        detail: 'Merge requires a clean index before checkout/merge. Resolve or stash local changes first.',
        gitStderr: status.modified.join('\n'),
      );
    }

    await _assertExpectedBase(ref: baseRef, expectedBaseSha: expectedBaseSha);
  }

  /// Git replaces an ignored file without asking, so its own refusal covers
  /// only part of what a user can lose.
  Future<void> _assertNoUntrackedOverlap({required String branch, required String baseRef}) async {
    final overlap = await _wrapGit('Failed to check for untracked files in the way of the merge', () async {
      final incoming = {
        for (final range in ['HEAD..$baseRef', '$baseRef...$branch'])
          ...await _gitPort.diffNameOnly(_worktreePath, projectDir: _projectDir, against: range, diffFilter: 'd'),
      };
      if (incoming.isEmpty) return const <String>[];
      final untracked = await _gitPort.untrackedFiles(_worktreePath, projectDir: _projectDir, includeIgnored: true);
      return _overlappingPaths(incoming: incoming, untracked: untracked);
    });
    if (overlap.isEmpty) return;
    const shown = 10;
    final more = overlap.length > shown ? ' and ${overlap.length - shown} more' : '';
    throw PreMergeInvariantException(
      reason: UntrackedOverlap(paths: overlap),
      detail:
          'The merge would overwrite untracked files: ${overlap.take(shown).join(', ')}$more. '
          'Move or remove them, then try again.',
    );
  }

  /// The [untracked] paths that equal an [incoming] path, contain one, or lie
  /// beneath one.
  static List<String> _overlappingPaths({required Set<String> incoming, required List<String> untracked}) {
    final incomingParents = {for (final path in incoming) ..._parents(path)};
    return [
      for (final entry in untracked)
        // Git lists a nested repository as its directory with a trailing slash.
        if (entry.endsWith('/') ? entry.substring(0, entry.length - 1) : entry case final path
            when incoming.contains(path) || incomingParents.contains(path) || _parents(path).any(incoming.contains))
          path,
    ]..sort();
  }

  static Iterable<String> _parents(String path) sync* {
    for (var end = path.lastIndexOf('/'); end > 0; end = path.lastIndexOf('/', end - 1)) {
      yield path.substring(0, end);
    }
  }

  Future<void> _assertExpectedBase({required String ref, required String? expectedBaseSha}) async {
    final expected = expectedBaseSha?.trim();
    if (expected != null && expected.isNotEmpty) {
      final actual = await _revParse(ref, failureMessage: 'Failed to verify target branch SHA');
      if (actual != expected) {
        throw PreMergeInvariantException(
          reason: TargetShaMismatch(expected: expected, actual: actual),
          detail: 'Merge target $ref moved before merge entry.',
          gitStderr: 'expected $expected, actual $actual',
        );
      }
    }
  }

  Future<String> _revParse(String ref, {required String failureMessage}) async {
    return _wrapGit(failureMessage, () => _gitPort.revParse(_worktreePath, ref, projectDir: _projectDir));
  }

  Future<T> _wrapGit<T>(String failureMessage, Future<T> Function() action) async {
    try {
      return await action();
    } on WorkflowGitException catch (e) {
      throw _toWorktreeException(failureMessage, e);
    }
  }

  static PreMergeInvariantException _refusedByGit(String message, WorkflowGitException e) {
    final detail = (e.stderr.isNotEmpty ? e.stderr : e.stdout).trim();
    return PreMergeInvariantException(
      reason: const RefusedByGit(),
      detail: detail.isEmpty ? message : '$message: $detail',
      exitCode: e.exitCode,
    );
  }

  static WorktreeException _toWorktreeException(String message, WorkflowGitException e) {
    final detail = e.stderr.isNotEmpty ? e.stderr : e.stdout;
    return WorktreeException(message, gitStderr: detail, exitCode: e.exitCode);
  }
}
