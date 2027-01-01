import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show Task;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'task_service.dart';

/// Metadata about a created git worktree.
class WorktreeInfo {
  final String path;
  final String branch;
  final DateTime createdAt;

  const new({required this.path, required this.branch, required this.createdAt});

  Map<String, dynamic> toJson() => {'path': path, 'branch': branch, 'createdAt': createdAt.toIso8601String()};

  factory fromJson(Map<String, dynamic> json) => WorktreeInfo(
    path: json['path'] as String,
    branch: json['branch'] as String,
    createdAt: DateTime.parse(json['createdAt'] as String),
  );
}

/// Thrown when a git worktree operation fails.
class WorktreeException implements Exception {
  final String message;
  final String? gitStderr;
  final int? exitCode;

  const new(this.message, {this.gitStderr, this.exitCode});

  @override
  String toString() {
    final buffer = StringBuffer('WorktreeException: $message');
    if (gitStderr != null && gitStderr!.isNotEmpty) {
      buffer.write('\ngit stderr: $gitStderr');
    }
    if (exitCode != null) {
      buffer.write(' (exit code: $exitCode)');
    }
    return buffer.toString();
  }
}

/// Thrown when a worktree operation needs the runtime's local repository and
/// the runtime has none: it was started from its data directory, whose
/// workspace agents can write and which is never a project repository.
class NoLocalRepositoryException extends WorktreeException {
  const new()
    : super(
        'This runtime has no local repository (it was started from its data directory); '
        'assign the task a registered project',
      );
}

/// Thrown when git is not available on the system.
class GitNotFoundException implements Exception {
  @override
  String toString() => 'GitNotFoundException: git is not installed or not in PATH';
}

final class _RegisteredWorktree {
  final String path;
  final String? branch;

  const new({required this.path, required this.branch});
}

/// Git worktree lifecycle manager for tasks that declare worktree isolation.
///
/// Worktrees are keyed by the caller-supplied `taskId`, which must be globally
/// unique (UUID v4). Never introduce path derivation from shared-identity
/// fields — doing so would re-open the cross-run contamination class that
/// DartClaw's UUID-keyed design currently prevents by construction.
///
/// Creates isolated git worktrees with dedicated branches, giving each caller
/// a sandboxed working directory. On task completion, the worktree and
/// branch are cleaned up. On failure, preserved for inspection.
///
/// When a [Project] is passed to [create], the worktree is created from the
/// project's clone directory using `origin/<defaultBranch>` as the start point.
/// When no project is provided, the constructor-supplied local repository
/// (`projectDir`) and [baseRef] are used; a manager without one refuses that
/// case with [NoLocalRepositoryException].
class WorktreeManager {
  static final _log = Logger('WorktreeManager');

  final String? _projectDir;
  final String _baseRef;
  final int _staleTimeoutHours;
  final String _worktreesDir;
  final Map<String, WorktreeInfo> _worktrees = {};
  final TaskEffects? effects;
  final Future<Task?> Function(String taskId)? _taskLookup;
  final Future<Project?> Function(String projectId)? _projectLookup;
  bool? _gitAvailable;

  /// Injectable git runner for testing.
  final GitRunner _runGit;

  new({
    required String dataDir,
    required String? projectDir,
    this.effects,
    String baseRef = 'main',
    int staleTimeoutHours = 24,
    String? worktreesDir,
    Future<Task?> Function(String taskId)? taskLookup,
    Future<Project?> Function(String projectId)? projectLookup,
    GitRunner? processRunner,
  }) : _projectDir = projectDir,
       _baseRef = baseRef,
       _staleTimeoutHours = staleTimeoutHours,
       _worktreesDir = worktreesDir ?? p.join(dataDir, 'worktrees'),
       _taskLookup = taskLookup,
       _projectLookup = projectLookup,
       _runGit = processRunner ?? runGit;

  /// The repository whose worktrees this manager creates for [project]: its
  /// clone, or the constructor's local repository when [project] is null.
  ///
  /// Throws [NoLocalRepositoryException] when [project] is null and this
  /// manager has no local repository.
  String projectDirFor(Project? project) => project?.localPath ?? _localRepository;

  String get _localRepository => _projectDir ?? (throw const NoLocalRepositoryException());

  /// Creates a new git worktree for the given task.
  ///
  /// When [project] is provided, the worktree is created from the project's
  /// clone directory using `origin/<defaultBranch>` as the start point, via a
  /// single-step `git worktree add <path> -b <branch> origin/<branch>` command.
  ///
  /// When [project] is null, falls back to the constructor-provided defaults:
  /// two-step `git branch` + `git worktree add` from the local base ref.
  ///
  /// Without [createBranch] the worktree has [baseRef] itself checked out when
  /// that is a local branch no other worktree holds, else a new branch cut from
  /// it; the returned [WorktreeInfo.branch] says which. With [ownBranchWhenHeld]
  /// false a branch another worktree holds is refused instead.
  ///
  /// Throws [NoLocalRepositoryException] before any Git runs when [project] is
  /// null and this manager has no local repository.
  /// Throws [GitNotFoundException] if git is not available.
  /// Throws [WorktreeException] on git failure (with stderr output).
  Future<WorktreeInfo> create(
    String taskId, {
    String? baseRef,
    Project? project,
    bool createBranch = true,
    bool ownBranchWhenHeld = true,
    Map<String, dynamic>? existingWorktreeJson,
  }) async {
    final effectiveProjectDir = projectDirFor(project);
    await _ensureGitAvailable();

    final worktreePath = p.join(_worktreesDir, taskId);
    final persistedInfo = _parseWorktreeInfo(existingWorktreeJson);

    // Create parent directory
    await Directory(_worktreesDir).create(recursive: true);

    final task = effects == null || !createBranch ? null : await _taskLookup?.call(taskId);
    if (task != null) await effects!.requireClear(taskId);
    final adopted = await _reconcileExistingState(
      taskId: taskId,
      worktreePath: worktreePath,
      workingDirectory: effectiveProjectDir,
      createBranch: createBranch,
      attachedBranch: _trimmedOrNull(baseRef),
      persistedInfo: persistedInfo,
      protected: task != null,
    );
    if (adopted != null) {
      return adopted;
    }

    final newBranch = createBranch ? await _resolveBranchName(taskId, projectDir: effectiveProjectDir) : null;
    final String branch;
    Future<(List<String>, String)> attachment(String ref) => _attachment(
      taskId,
      worktreePath,
      ref,
      workingDirectory: effectiveProjectDir,
      ownBranchWhenHeld: ownBranchWhenHeld,
    );

    TaskEffect? claim;
    Future<String> pin(String ref) async {
      if (task == null) return ref;
      final result = await _runGit(['rev-parse', '--verify', '$ref^{commit}'], workingDirectory: effectiveProjectDir);
      if (result.exitCode != 0) throw WorktreeException('Missing task base $ref');
      final digest = (result.stdout as String).trim();
      claim = await effects!.claim(
        task,
        'worktree',
        worktreePath,
        intent: {
          'digest': digest,
          'repo': effectiveProjectDir,
          'branch': newBranch!,
          'createdAt': DateTime.now().toUtc().toIso8601String(),
          'projectId': project?.id ?? task.projectId,
        },
      );
      return digest;
    }

    if (project != null) {
      // Project-backed: create from remote tracking ref by default, but stay
      // on the local default branch when the project has no remote.
      final hasExplicitBaseRef = baseRef != null && baseRef.trim().isNotEmpty;
      final hasRemote = project.remoteUrl.isNotEmpty;
      final fallbackBaseRef = _fallbackBaseRef(project.defaultBranch, hasRemote: hasRemote);
      final requestedBaseRef = hasExplicitBaseRef
          ? normalizeGitRefOperand(baseRef.trim(), label: 'worktree base ref')
          : fallbackBaseRef;
      final effectiveBaseRef = await _resolveProjectBaseRef(
        requestedBaseRef: requestedBaseRef,
        defaultBranch: project.defaultBranch,
        hasRemote: hasRemote,
        workingDirectory: effectiveProjectDir,
        preserveLocalRef: hasExplicitBaseRef,
      );
      final List<String> args;
      (args, branch) = newBranch == null
          ? await attachment(effectiveBaseRef)
          : (['worktree', 'add', worktreePath, '-b', newBranch, await pin(effectiveBaseRef)], newBranch);
      final worktreeResult = await _runGit(args, workingDirectory: effectiveProjectDir);
      if (worktreeResult.exitCode != 0) {
        throw WorktreeException(
          'Failed to create worktree at $worktreePath',
          gitStderr: (worktreeResult.stderr as String).trim(),
          exitCode: worktreeResult.exitCode,
        );
      }
      if (!createBranch) {
        _log.info('Attached worktree $worktreePath to ref $effectiveBaseRef on branch $branch');
      }
    } else {
      // Local fallback: two-step branch + worktree creation.
      final ref = normalizeGitRefOperand(baseRef ?? _baseRef, label: 'worktree base ref');
      if (newBranch != null) {
        final branchResult = await _runGit([
          'branch',
          '--',
          newBranch,
          await pin(ref),
        ], workingDirectory: effectiveProjectDir);
        if (branchResult.exitCode != 0) {
          throw WorktreeException(
            'Failed to create branch $newBranch from $ref',
            gitStderr: (branchResult.stderr as String).trim(),
            exitCode: branchResult.exitCode,
          );
        }
      }
      final List<String> worktreeArgs;
      (worktreeArgs, branch) = newBranch == null
          ? await attachment(ref)
          : (['worktree', 'add', worktreePath, newBranch], newBranch);
      final worktreeResult = await _runGit(worktreeArgs, workingDirectory: effectiveProjectDir);
      if (worktreeResult.exitCode != 0) {
        if (createBranch) {
          // Clean up the branch if worktree creation fails
          await _runGit(['branch', '--delete', branch], workingDirectory: effectiveProjectDir);
        }
        throw WorktreeException(
          'Failed to create worktree at $worktreePath',
          gitStderr: (worktreeResult.stderr as String).trim(),
          exitCode: worktreeResult.exitCode,
        );
      }
    }

    final info = WorktreeInfo(path: worktreePath, branch: branch, createdAt: DateTime.now());
    if (claim case final effect?) await effects!.publish(effect);
    _worktrees[taskId] = info;
    _log.info(
      'Created worktree for task $taskId at $worktreePath '
      '(branch: $branch, project: ${project?.id ?? "_local"})',
    );
    return info;
  }

  /// The Git arguments that attach [worktreePath] to [ref], and the branch it then has checked out.
  ///
  /// Commits made in the worktree must advance a branch, or they are lost when
  /// it is removed. Git checks a branch out in one worktree only, and detaches
  /// on a ref that is none (a remote-tracking ref, a commit), so both cases get
  /// a branch named after [taskId]. A ref that does not resolve is left to Git,
  /// which may still find it on a remote.
  Future<(List<String>, String)> _attachment(
    String taskId,
    String worktreePath,
    String ref, {
    required String workingDirectory,
    required bool ownBranchWhenHeld,
  }) async {
    final needsOwnBranch = await _localRefExists('refs/heads/$ref', workingDirectory)
        ? ownBranchWhenHeld && await _isCheckedOut(ref, workingDirectory: workingDirectory)
        : await _localRefExists(ref, workingDirectory);
    if (!needsOwnBranch) return (['worktree', 'add', worktreePath, ref], ref);
    final branch = await _resolveBranchName(taskId, projectDir: workingDirectory);
    return (['worktree', 'add', worktreePath, '-b', branch, ref], branch);
  }

  Future<bool> _isCheckedOut(String branch, {required String workingDirectory}) async =>
      (await _listRegisteredWorktrees(workingDirectory: workingDirectory)).any((worktree) => worktree.branch == branch);

  Future<String> _resolveProjectBaseRef({
    required String requestedBaseRef,
    required String defaultBranch,
    required bool hasRemote,
    required String workingDirectory,
    required bool preserveLocalRef,
  }) async {
    if (requestedBaseRef.trim().isEmpty) {
      return _fallbackBaseRef(defaultBranch, hasRemote: hasRemote);
    }
    final trimmed = normalizeGitRefOperand(requestedBaseRef, label: 'worktree base ref');
    if (trimmed.startsWith('origin/') || trimmed.startsWith('refs/')) return trimmed;
    if (preserveLocalRef && trimmed != defaultBranch && await _localRefExists(trimmed, workingDirectory)) {
      return trimmed;
    }
    if (!hasRemote) {
      return trimmed;
    }
    return 'origin/$trimmed';
  }

  String _fallbackBaseRef(String defaultBranch, {required bool hasRemote}) {
    final fallback = defaultBranch.trim().isEmpty ? 'main' : defaultBranch.trim();
    final safeFallback = normalizeGitRefOperand(fallback, label: 'project default branch');
    return hasRemote ? 'origin/$safeFallback' : safeFallback;
  }

  Future<bool> _localRefExists(String ref, String workingDirectory) async {
    final safeRef = normalizeGitRefOperand(ref, label: 'worktree base ref');
    final result = await _runGit(['rev-parse', '--verify', '--quiet', safeRef], workingDirectory: workingDirectory);
    return result.exitCode == 0;
  }

  /// Removes the worktree and attempts branch deletion.
  ///
  /// [forceDeleteBranch] discards only the exact task-owned branch after its
  /// commits have been integrated; attached branches are preserved in that mode.
  ///
  /// When [project] is provided, uses the project's [localPath] as the git
  /// working directory for removal. Falls back to the constructor-provided
  /// [projectDir] when [project] is null.
  ///
  /// Logs warnings on Git failure but does not throw — cleanup is best-effort —
  /// except [NoLocalRepositoryException], thrown before any Git runs.
  Future<void> cleanup(String taskId, {Project? project, bool forceDeleteBranch = false}) async {
    final effectiveProjectDir = projectDirFor(project);
    final info = _worktrees[taskId];
    final worktreePath = info?.path ?? p.join(_worktreesDir, taskId);
    final branch = normalizeGitRefOperand(info?.branch ?? 'dartclaw/task-$taskId', label: 'worktree branch');

    final removeResult = await _runGit(['worktree', 'remove', worktreePath], workingDirectory: effectiveProjectDir);
    if (removeResult.exitCode != 0) {
      _log.warning(
        'Failed to remove worktree for task $taskId: '
        '${(removeResult.stderr as String).trim()}',
      );
    }

    if (!forceDeleteBranch || branch == 'dartclaw/task-$taskId') {
      final branchResult = await _runGit([
        'branch',
        forceDeleteBranch ? '-D' : '--delete',
        branch,
      ], workingDirectory: effectiveProjectDir);
      if (branchResult.exitCode != 0) {
        _log.warning(
          'Failed to delete branch $branch for task $taskId: '
          '${(branchResult.stderr as String).trim()}',
        );
      }
    }

    _worktrees.remove(taskId);
    _log.info('Cleaned up worktree for task $taskId');
  }

  /// Reaps worktrees older than [_staleTimeoutHours] whose task is terminal and belongs to no workflow run.
  ///
  /// A run's own cleanup owns its worktrees, named after the run or after a step's task, because a paused run may
  /// still need the work of a finished step. Every worktree left in place gets a warning.
  Future<void> detectStaleWorktrees() async {
    final dir = Directory(_worktreesDir);
    if (!dir.existsSync()) return;

    final threshold = DateTime.now().subtract(Duration(hours: _staleTimeoutHours));

    await for (final entity in dir.list()) {
      if (entity is! Directory) continue;
      final stat = await entity.stat();
      if (!stat.changed.isBefore(threshold)) {
        continue;
      }

      final taskId = p.basename(entity.path);
      final task = await _taskLookup?.call(taskId);
      if (task == null) {
        _log.warning(
          'Stale worktree at ${entity.path} matches no task, leaving in place. If no workflow run needs it, check it '
          'for uncommitted work and remove it by hand with `git worktree remove`',
        );
        continue;
      }
      if (task.workflowRunId case final runId?) {
        _log.warning(
          'Stale worktree at ${entity.path} belongs to workflow run $runId, leaving in place. If the run has ended, '
          'check it for uncommitted work and remove it by hand with `git worktree remove`',
        );
        continue;
      }
      if (!task.status.terminal) {
        _log.warning(
          'Stale worktree detected: $taskId (created ${stat.changed.toIso8601String()}, '
          'threshold: ${_staleTimeoutHours}h) — owning task ${task.id} is ${task.status.name}, leaving in place',
        );
        continue;
      }

      try {
        final reapWorkingDir = await _resolveReapWorkingDirectory(task);
        await _reapWorktreePath(entity.path, workingDirectory: reapWorkingDir);
        _worktrees.remove(taskId);
        _log.info(
          'Reaped stale worktree $taskId at ${entity.path} '
          '(owning task ${task.status.name}, repo: $reapWorkingDir, threshold: ${_staleTimeoutHours}h)',
        );
      } catch (error) {
        _log.warning('Failed to reap stale worktree $taskId at ${entity.path}; leaving in place: $error');
      }
    }
  }

  /// Returns worktree info for a task, or null if no worktree exists.
  WorktreeInfo? getWorktreeInfo(String taskId) => _worktrees[taskId];

  Future<void> _ensureGitAvailable() async {
    if (_gitAvailable == true) return;
    if (_gitAvailable == false) throw GitNotFoundException();

    final result = await _runGit(['--version']);
    if (result.exitCode != 0) {
      _gitAvailable = false;
      throw GitNotFoundException();
    }
    _gitAvailable = true;
  }

  /// Derives a unique branch name, appending `-N` suffix on collision.
  Future<String> _resolveBranchName(String taskId, {required String projectDir}) async {
    final base = normalizeGitRefOperand('dartclaw/task-$taskId', label: 'worktree branch');

    if (!await _branchExists(base, projectDir: projectDir)) return base;

    for (var i = 2; i <= 100; i++) {
      final candidate = '$base-$i';
      if (!await _branchExists(candidate, projectDir: projectDir)) return candidate;
    }

    throw WorktreeException('Could not find available branch name for task $taskId');
  }

  Future<bool> _branchExists(String branchName, {required String projectDir}) async {
    final result = await _runGit(['branch', '--list', branchName], workingDirectory: projectDir);
    return (result.stdout as String).trim().isNotEmpty;
  }

  WorktreeInfo? _parseWorktreeInfo(Map<String, dynamic>? json) {
    if (json == null) return null;
    try {
      return WorktreeInfo.fromJson(json);
    } catch (_) {
      return null; // Persisted worktree state is malformed — treat as absent.
    }
  }

  Future<WorktreeInfo?> _reconcileExistingState({
    required String taskId,
    required String worktreePath,
    required String workingDirectory,
    required bool createBranch,
    required String? attachedBranch,
    required WorktreeInfo? persistedInfo,
    required bool protected,
  }) async {
    final inMemory = _worktrees[taskId];
    final registered = await _registeredWorktreeForPath(worktreePath, workingDirectory: workingDirectory);
    final dirExists = Directory(worktreePath).existsSync();

    if (inMemory != null &&
        dirExists &&
        registered != null &&
        _samePath(inMemory.path, worktreePath) &&
        _samePath(registered.path, worktreePath) &&
        registered.branch == inMemory.branch) {
      return inMemory;
    }

    if (protected &&
        (dirExists || registered != null || persistedInfo != null) &&
        (!dirExists ||
            registered == null ||
            persistedInfo == null ||
            !_samePath(persistedInfo.path, worktreePath) ||
            registered.branch != persistedInfo.branch)) {
      throw WorktreeException('Missing or mismatched task checkout at $worktreePath');
    }

    if (dirExists && registered != null) {
      final expectedInfo = persistedInfo ?? inMemory;
      final expectedPath = expectedInfo?.path ?? worktreePath;
      final expectedBranch = expectedInfo?.branch ?? attachedBranch ?? registered.branch;
      if (_samePath(expectedPath, worktreePath) &&
          _samePath(registered.path, worktreePath) &&
          expectedBranch != null &&
          registered.branch == expectedBranch) {
        final adopted =
            expectedInfo ?? WorktreeInfo(path: worktreePath, branch: expectedBranch, createdAt: DateTime.now());
        _worktrees[taskId] = adopted;
        _log.info('Adopted existing worktree for task $taskId at $worktreePath (branch: ${adopted.branch})');
        return adopted;
      }

      await _removeRegisteredWorktree(worktreePath, workingDirectory: workingDirectory);
      await _deleteDirectoryIfExists(worktreePath);
      return null;
    }

    if (dirExists && registered == null) {
      await _deleteDirectoryIfExists(worktreePath);
      return null;
    }

    if (!dirExists && registered != null) {
      await _pruneDanglingWorktrees(workingDirectory);
    }
    return null;
  }

  Future<_RegisteredWorktree?> _registeredWorktreeForPath(
    String worktreePath, {
    required String workingDirectory,
  }) async {
    final entries = await _listRegisteredWorktrees(workingDirectory: workingDirectory);
    for (final entry in entries) {
      if (_samePath(entry.path, worktreePath)) {
        return entry;
      }
    }
    return null;
  }

  Future<List<_RegisteredWorktree>> _listRegisteredWorktrees({required String workingDirectory}) async {
    final result = await _runGit(['worktree', 'list', '--porcelain'], workingDirectory: workingDirectory);
    if (result.exitCode != 0) {
      throw WorktreeException(
        'Failed to list git worktrees',
        gitStderr: (result.stderr as String).trim(),
        exitCode: result.exitCode,
      );
    }

    final lines = (result.stdout as String).split('\n');
    final entries = <_RegisteredWorktree>[];
    String? currentPath;
    String? currentBranch;
    void flush() {
      if (currentPath != null) {
        entries.add(_RegisteredWorktree(path: currentPath!, branch: currentBranch));
      }
      currentPath = null;
      currentBranch = null;
    }

    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) {
        flush();
        continue;
      }
      if (trimmed.startsWith('worktree ')) {
        currentPath = trimmed.substring('worktree '.length);
        continue;
      }
      if (trimmed.startsWith('branch ')) {
        final rawBranch = trimmed.substring('branch '.length);
        currentBranch = rawBranch.startsWith('refs/heads/') ? rawBranch.substring('refs/heads/'.length) : rawBranch;
      }
    }
    flush();
    return entries;
  }

  Future<void> _removeRegisteredWorktree(String worktreePath, {required String workingDirectory}) async {
    final result = await _runGit(['worktree', 'remove', '--force', worktreePath], workingDirectory: workingDirectory);
    if (result.exitCode != 0) {
      throw WorktreeException(
        'Failed to remove registered worktree at $worktreePath',
        gitStderr: (result.stderr as String).trim(),
        exitCode: result.exitCode,
      );
    }
  }

  Future<void> _pruneDanglingWorktrees(String workingDirectory) async {
    final result = await _runGit(['worktree', 'prune'], workingDirectory: workingDirectory);
    if (result.exitCode != 0) {
      throw WorktreeException(
        'Failed to prune dangling worktrees',
        gitStderr: (result.stderr as String).trim(),
        exitCode: result.exitCode,
      );
    }
  }

  /// The repository that tracks [task]'s worktree: its project's clone, or the local repository when the task has no
  /// project or its project cannot be resolved.
  Future<String> _resolveReapWorkingDirectory(Task task) async {
    final projectLookup = _projectLookup;
    final projectId = task.projectId;
    if (projectLookup == null || projectId == null || projectId.isEmpty || projectId == '_local') {
      return _localRepository;
    }
    try {
      final project = await projectLookup(projectId);
      final localPath = project?.localPath;
      if (localPath == null || localPath.isEmpty) {
        return _localRepository;
      }
      return localPath;
    } catch (error) {
      _log.warning('Failed to resolve project $projectId for stale reap; using default repo: $error');
      return _localRepository;
    }
  }

  Future<void> _reapWorktreePath(String worktreePath, {required String workingDirectory}) async {
    final registered = await _registeredWorktreeForPath(worktreePath, workingDirectory: workingDirectory);
    if (registered != null) {
      await _removeRegisteredWorktree(worktreePath, workingDirectory: workingDirectory);
    }
    await _deleteDirectoryIfExists(worktreePath);
  }

  Future<void> _deleteDirectoryIfExists(String path) async {
    final directory = Directory(path);
    if (!directory.existsSync()) return;
    await directory.delete(recursive: true);
  }

  bool _samePath(String left, String right) => p.normalize(left) == p.normalize(right);

  String? _trimmedOrNull(String? value) {
    final trimmed = value?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }
}
