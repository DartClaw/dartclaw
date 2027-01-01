import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';
import 'package:uuid/uuid.dart';

import '../project/project_auth_support.dart' show GitHubRepositoryRef;
import 'channel_work_authority.dart';
import 'execution_surface.dart';
import 'host_worktree_git.dart';
import 'merge_executor.dart';
import 'pr_creator.dart';
import 'remote_push_service.dart';
import 'review_resolvers.dart';
import 'task_file_guard.dart';
import 'task_project_ref.dart';
import 'task_service.dart';
import 'worktree_cleanup.dart';
import 'worktree_manager.dart';

/// Runs a revision on the original channel. Completes on successful work,
/// even if posting its reply failed. Throws if the turn could not complete.
typedef PushBackFeedbackDelivery = Future<void> Function({required Task task, required String feedback});

/// The feedback row recording [resolver]'s [resolution] of [task]'s review at [at]: the one row builder of every task
/// review path, so each row carries the task's project and workflow run alike.
ReviewFeedback taskReviewFeedback(
  Task task,
  ReviewFeedbackResolution resolution, {
  String text = '',
  required ReviewResolver resolver,
  required DateTime at,
}) => ReviewFeedback(
  id: const Uuid().v4(),
  taskId: task.id,
  runId: task.workflowRunId,
  projectId: taskProjectId(task),
  resolution: resolution,
  text: text,
  resolver: resolver,
  createdAt: at,
);

/// Result of a task review action.
sealed class ReviewResult {
  const new();
}

/// Review action succeeded.
final class ReviewSuccess extends ReviewResult {
  final Task task;

  const new(this.task);
}

/// An automatic accept is held until a person reviews [paths].
final class ReviewExecutionSurfaceHold extends ReviewResult {
  final String taskId;
  final List<String> paths;

  const new({required this.taskId, required this.paths});

  String get message =>
      'Execution surface changes require a person to review ${paths.join(', ')}. '
      'Accept this task in the web UI or through the API; an agent tool cannot approve this hold.';
}

/// Review action failed because the merge produced conflicts.
final class ReviewMergeConflict extends ReviewResult {
  final String taskId;
  final String taskTitle;
  final List<String> conflictingFiles;
  final String details;

  const new({required this.taskId, required this.taskTitle, required this.conflictingFiles, required this.details});
}

/// Review action failed because the task does not exist.
final class ReviewNotFound extends ReviewResult {
  final String taskId;

  const new(this.taskId);
}

/// Review action failed because the task can no longer transition.
final class ReviewInvalidTransition extends ReviewResult {
  final String taskId;
  final TaskStatus oldStatus;
  final TaskStatus targetStatus;
  final TaskStatus currentStatus;

  const new({required this.taskId, required this.oldStatus, required this.targetStatus, required this.currentStatus});

  String get message => 'Cannot transition from ${oldStatus.name} to ${targetStatus.name}';
}

/// Review action failed due to invalid input.
final class ReviewInvalidRequest extends ReviewResult {
  final String message;
  final String field;

  const new(this.message, {required this.field});
}

/// Review action failed during execution.
final class ReviewActionFailed extends ReviewResult {
  final String message;

  const new(this.message);
}

/// Shared lifecycle service for task review actions.
class TaskReviewService {
  static final _log = Logger('TaskReviewService');

  final TaskService _tasks;
  final ChannelWorkAuthority _workAuthority;
  final WorktreeManager? _worktreeManager;
  final TaskFileGuard? _taskFileGuard;
  final MergeExecutor? _mergeExecutor;
  final RemotePushService? _remotePushService;
  final PrCreator? _prCreator;
  final ProjectService? _projectService;
  final String? _dataDir;
  final String _mergeStrategy;
  final String _baseRef;
  final PushBackFeedbackDelivery? _pushBackFeedbackDelivery;
  final GitRunner _runGit;
  final Map<String, Future<void>> _reviewLocks = <String, Future<void>>{};

  new({
    required TaskService tasks,
    ChannelWorkAuthority workAuthority = const ChannelWorkAuthority.unavailable(),
    WorktreeManager? worktreeManager,
    TaskFileGuard? taskFileGuard,
    MergeExecutor? mergeExecutor,
    RemotePushService? remotePushService,
    PrCreator? prCreator,
    ProjectService? projectService,
    String? dataDir,
    String mergeStrategy = 'squash',
    String baseRef = 'main',
    PushBackFeedbackDelivery? pushBackFeedbackDelivery,
    GitRunner? processRunner,
  }) : _tasks = tasks,
       _workAuthority = workAuthority,
       _worktreeManager = worktreeManager,
       _taskFileGuard = taskFileGuard,
       _mergeExecutor = mergeExecutor,
       _remotePushService = remotePushService,
       _prCreator = prCreator,
       _projectService = projectService,
       _dataDir = dataDir,
       _mergeStrategy = mergeStrategy,
       _baseRef = baseRef,
       _pushBackFeedbackDelivery = pushBackFeedbackDelivery,
       _runGit = processRunner ?? runGit;

  /// Builds a channel-facing review handler backed by this service, recording each click's sender as
  /// [channelReviewResolver] classifies it against [adminSenders].
  ///
  /// A click that names no channel type or sender is refused, because its row could not say who resolved it.
  ChannelReviewHandler channelReviewHandler({required List<String> adminSenders, String trigger = 'channel'}) {
    return (taskId, action, {String? comment, String? channelType, String? senderId, ChannelActionRoute? route}) async {
      if (channelType == null || senderId == null) {
        return const ChannelReviewError('This review click names no sender, so it cannot be recorded.');
      }
      if (route == null) return ChannelReviewError('No task found with ID ${_shortTaskId(taskId)}.');
      return reviewForChannel(
        taskId,
        action,
        comment: comment,
        trigger: trigger,
        route: route,
        resolver: channelReviewResolver(channelType: channelType, senderId: senderId, adminSenders: adminSenders),
      );
    };
  }

  /// Executes a review action for [taskId]; the transition commits one feedback row recording the round as
  /// [resolver]'s.
  Future<ReviewResult> review(
    String taskId,
    String action, {
    String? comment,
    required String trigger,
    required ReviewResolver resolver,
    RunOrigin? channelCaller,
    ChannelActionRoute? route,
  }) async {
    return _withTaskLock(
      taskId,
      () => _reviewUnlocked(
        taskId,
        action,
        comment: comment,
        trigger: trigger,
        resolver: resolver,
        channelCaller: channelCaller,
        route: route,
      ),
    );
  }

  /// Executes a review action and maps the outcome to a channel response.
  Future<ChannelReviewResult> reviewForChannel(
    String taskId,
    String action, {
    String? comment,
    String trigger = 'channel',
    required ReviewResolver resolver,
    required ChannelActionRoute route,
  }) async {
    final result = await review(taskId, action, comment: comment, trigger: trigger, resolver: resolver, route: route);
    return switch (result) {
      ReviewSuccess(:final task) => ChannelReviewSuccess(taskTitle: task.title, action: action),
      ReviewExecutionSurfaceHold(:final message) => ChannelReviewError(message),
      ReviewMergeConflict(:final taskTitle) => ChannelReviewMergeConflict(taskTitle: taskTitle),
      ReviewNotFound(taskId: final missingTaskId) => ChannelReviewError(
        'No task found with ID ${_shortTaskId(missingTaskId)}.',
      ),
      ReviewInvalidTransition(taskId: final invalidTaskId, currentStatus: final currentStatus) => ChannelReviewError(
        'Task ${_shortTaskId(invalidTaskId)} is not in review (current status: ${currentStatus.name}).',
      ),
      ReviewInvalidRequest(:final message) => ChannelReviewError(message),
      ReviewActionFailed(:final message) => ChannelReviewError(message),
    };
  }

  Future<ReviewResult> _reviewUnlocked(
    String taskId,
    String action, {
    String? comment,
    required String trigger,
    required ReviewResolver resolver,
    required RunOrigin? channelCaller,
    required ChannelActionRoute? route,
  }) async {
    final normalizedAction = action.trim();
    if (normalizedAction.isEmpty) {
      return const ReviewInvalidRequest('action must not be empty', field: 'action');
    }
    final targetStatus = switch (normalizedAction) {
      'accept' => TaskStatus.accepted,
      'reject' => TaskStatus.rejected,
      'push_back' => TaskStatus.running,
      _ => null,
    };
    if (targetStatus == null) {
      return const ReviewInvalidRequest('action must be one of: accept, reject, push_back', field: 'action');
    }

    final trimmedComment = comment?.trim();
    final isPushBack = normalizedAction == 'push_back';
    if (isPushBack && (trimmedComment == null || trimmedComment.isEmpty)) {
      return const ReviewInvalidRequest('comment must not be empty for push_back', field: 'comment');
    }

    Task? task;
    TaskStatus? oldStatus;
    var forceDeleteBranch = false;

    try {
      task = await _tasks.get(taskId);
      if (task == null ||
          (channelCaller != null && !await _workAuthority.allowsTask(_tasks, task, channelCaller)) ||
          (route != null && !await _canReviewFromPost(task, route, resolver.id))) {
        return ReviewNotFound(taskId);
      }
      oldStatus = task.status;
      final effects = _tasks.effects;
      await effects?.requireClear(taskId, accepting: targetStatus == TaskStatus.accepted);
      // Only the executor can accept directly from running under its automatic review policy.
      if (oldStatus != TaskStatus.review) {
        return ReviewInvalidTransition(
          taskId: taskId,
          oldStatus: oldStatus,
          targetStatus: targetStatus,
          currentStatus: oldStatus,
        );
      }

      if (targetStatus == TaskStatus.accepted) {
        if (task.worktreeJson != null && !task.isWorkflowOwnedGitTask && trigger != 'user' && trigger != 'channel') {
          final worktree = WorktreeInfo.fromJson(task.worktreeJson!);
          var baseRef = _baseRef;
          final project = await _cleanupProjectForTask(task);
          if (taskTargetsExternalProject(task) && project == null) {
            return ReviewActionFailed('Project "${taskProjectId(task)}" not found.');
          }
          final projectDir = project?.localPath ?? _worktreeManager?.projectDirFor(null) ?? _mergeExecutor?.projectDir;
          if (projectDir == null) {
            return const ReviewActionFailed('Worktree infrastructure is not available to inspect the task worktree.');
          }
          if (project != null) {
            baseRef = await executionSurfaceBaseRef(
              projectDir: projectDir,
              defaultBranch: project.defaultBranch,
              processRunner: _runGit,
            );
          }
          final paths = await executionSurfacePaths(
            projectDir: projectDir,
            worktreePath: worktree.path,
            baseRef: baseRef,
            branch: worktree.branch,
            processRunner: _runGit,
          );
          if (paths.isNotEmpty) {
            await _tasks.updateFields(
              taskId,
              configJson: {
                ...task.configJson,
                executionSurfaceHoldKey: {'paths': paths},
              },
            );
            return ReviewExecutionSurfaceHold(taskId: taskId, paths: paths);
          }
        }
        if (task.configJson.containsKey(executionSurfaceHoldKey)) {
          final config = {...task.configJson}..remove(executionSurfaceHoldKey);
          task = await _tasks.updateFields(taskId, configJson: config);
        }
      }

      final transitionTime = DateTime.now();
      final feedback = taskReviewFeedback(
        task,
        switch (targetStatus) {
          TaskStatus.accepted => ReviewFeedbackResolution.accept,
          TaskStatus.rejected => ReviewFeedbackResolution.reject,
          _ => ReviewFeedbackResolution.pushBack,
        },
        text: trimmedComment ?? '',
        resolver: resolver,
        at: transitionTime,
      );
      if (effects != null && targetStatus == TaskStatus.accepted) await _tasks.requireExecutionAuthority(task);
      if (targetStatus == TaskStatus.accepted && task.worktreeJson != null && !task.isWorkflowOwnedGitTask) {
        final isProjectBacked = taskTargetsExternalProject(task);

        if (isProjectBacked) {
          final earlyFailure = await _handleProjectAccept(task, feedback);
          if (earlyFailure != null) return earlyFailure;
          // null means push succeeded — continue to transition
        } else if (_mergeExecutor != null) {
          final worktreeInfo = WorktreeInfo.fromJson(task.worktreeJson!);
          final strategy = _mergeStrategy == 'merge' ? MergeStrategy.merge : MergeStrategy.squash;
          final projectDir = _mergeExecutor.projectDir;
          // A worktree already removed by hand has nothing left to commit; its branch still merges.
          if (projectDir != null && Directory(worktreeInfo.path).existsSync()) {
            final commitFailure = await _commitWorktreeChanges(task, projectDir, worktreeInfo.path);
            if (commitFailure != null) return commitFailure;
          }
          final revision = effects == null ? null : await _revision(projectDir!, worktreeInfo.path, 'HEAD');
          final base = effects == null ? null : await _revision(projectDir!, worktreeInfo.path, _baseRef);
          final claim = await effects?.claim(
            task,
            'merge',
            'merge:$projectDir:$_baseRef',
            intent: {'revision': revision, 'base': base, 'feedback': feedback.toJson()},
          );
          final MergeResult mergeResult;
          try {
            mergeResult = await _mergeExecutor.merge(
              branch: revision ?? worktreeInfo.branch,
              expectedBaseSha: base,
              baseRef: _baseRef,
              taskId: taskId,
              taskTitle: task.title,
              strategy: strategy,
            );
          } on PreMergeInvariantException catch (error) {
            if (claim != null) await effects!.release(claim);
            _log.warning('Merge refused for task $taskId: ${error.detail}');
            return ReviewActionFailed(error.detail);
          }
          if (mergeResult case MergeConflict(:final conflictingFiles, :final details)) {
            if (claim != null) await effects!.release(claim);
            await _persistConflictArtifact(taskId, mergeResult);
            return ReviewMergeConflict(
              taskId: taskId,
              taskTitle: task.title,
              conflictingFiles: conflictingFiles,
              details: details,
            );
          }
          if (claim != null && mergeResult is MergeSuccess) await effects!.confirm(claim, mergeResult.commitSha);
          forceDeleteBranch = mergeResult is MergeSuccess && strategy == MergeStrategy.squash;
        } else {
          return const ReviewActionFailed(
            'Merge infrastructure is not available. Use the web UI or configure merge support.',
          );
        }
      }

      final updated = await _tasks.transition(
        taskId,
        targetStatus,
        now: transitionTime,
        configJson: isPushBack ? {...task.configJson, 'pushBackComment': trimmedComment} : null,
        expectedVersion: task.version,
        trigger: trigger,
        feedback: feedback,
      );

      if (isPushBack && updated.deliveryOrigin.chat != null) {
        // A review from the active conversation must return before its revision can reserve that session.
        unawaited(_completeChannelRevision(updated, trimmedComment!));
      }

      // Cleanup must observe the committed task and its feedback, including after a lost writer.
      if ((targetStatus == TaskStatus.accepted || targetStatus == TaskStatus.rejected) &&
          task.worktreeJson != null &&
          !(targetStatus == TaskStatus.accepted && task.isWorkflowOwnedGitTask)) {
        final cleanupProject = await _cleanupProjectForTask(task);
        await cleanupWorktree(
          _worktreeManager,
          _taskFileGuard,
          taskId,
          project: cleanupProject,
          forceDeleteBranch: forceDeleteBranch,
        );
      }

      return ReviewSuccess(updated);
    } on ArgumentError {
      return ReviewNotFound(taskId);
    } on VersionConflictException {
      return const ReviewActionFailed('Task was modified concurrently. Please refresh and try again.');
    } on NoLocalRepositoryException catch (error) {
      return ReviewActionFailed(error.message);
    } on TamperedWorktreeException catch (error) {
      _log.warning('Refusing to ${_displayAction(normalizedAction)} task $taskId: $error');
      return ReviewActionFailed(error.toString());
    } on WorkAdmissionRefused catch (error) {
      return ReviewActionFailed(error.message);
    } on StateError {
      final currentTask = await _tasks.get(taskId);
      final previousStatus = oldStatus ?? currentTask?.status ?? TaskStatus.draft;
      return ReviewInvalidTransition(
        taskId: taskId,
        oldStatus: previousStatus,
        targetStatus: targetStatus,
        currentStatus: currentTask?.status ?? previousStatus,
      );
    } catch (error, stackTrace) {
      _log.warning(
        'Unexpected failure while attempting to ${_displayAction(normalizedAction)} task $taskId',
        error,
        stackTrace,
      );
      return const ReviewActionFailed('Review action failed. Please try again or use the web UI.');
    }
  }

  Future<bool> _canReviewFromPost(Task task, ChannelActionRoute route, String? sender) async {
    if (sender == null || sender.isEmpty) return false;
    try {
      return _workAuthority.allowsInteraction(await _tasks.workOrigin(task), route, sender);
    } on FormatException {
      return false;
    } on StateError {
      return false;
    }
  }

  Future<String> _revision(String repo, String path, String ref) async {
    final result = await _git(repo, path, ['rev-parse', '--verify', ref], action: 'identify reviewed revision');
    if (result.exitCode != 0) throw StateError('Cannot identify the reviewed revision');
    return _stdout(result).trim();
  }

  /// Handles the accept flow for project-backed tasks (push to remote + optional PR).
  ///
  /// Returns null on success (caller continues to transition), or a [ReviewResult]
  /// on failure (task stays in review).
  Future<ReviewResult?> _handleProjectAccept(Task task, ReviewFeedback feedback) async {
    if (_remotePushService == null || _projectService == null) {
      return const ReviewActionFailed('Push infrastructure is not available.');
    }

    final projectId = taskProjectId(task);
    if (projectId == null) {
      return const ReviewActionFailed('Task is not bound to a project.');
    }

    final project = await _projectService.get(projectId);
    if (project == null) {
      return ReviewActionFailed('Project "$projectId" not found.');
    }

    final worktreeInfo = WorktreeInfo.fromJson(task.worktreeJson!);
    final branch = worktreeInfo.branch;
    final prepareFailure = await _prepareProjectBranchForPush(task, project, worktreeInfo);
    if (prepareFailure != null) {
      return prepareFailure;
    }

    final effects = _tasks.effects;
    final revision = effects == null ? null : await _revision(project.localPath, worktreeInfo.path, 'HEAD');
    final destination = effects == null ? null : await _remotePushService.workflowPushDestination(project);
    final target = 'push:${destination == null ? '' : sha256.convert(utf8.encode(destination))}:$branch';
    final needsPr = project.pr.strategy == PrStrategy.githubPr && _prCreator != null;
    final intent = {'revision': revision, 'feedback': feedback.toJson(), 'needsPr': needsPr};
    if (await effects?.hasPush(task, target, revision!) ?? false) {
      return _handlePostPushArtifact(task.id, project, branch, task, intent);
    }
    if (effects != null) await _tasks.requireExecutionAuthority(task);
    final claim = await effects?.claim(task, 'push', target, intent: intent);
    final pushResult = await _remotePushService.push(
      project: project,
      branch: branch,
      sourceRevision: revision,
      expectedDestination: destination,
    );

    switch (pushResult) {
      case PushSuccess():
        if (claim != null) await effects!.confirm(claim, revision!);
        return _handlePostPushArtifact(task.id, project, branch, task, intent);

      case PushAuthFailure(:final details):
        await _persistPushErrorArtifact(task.id, 'Authentication failed: $details');
        return ReviewActionFailed('Failed to push branch: $details');

      case PushRejected(:final reason):
        await _persistPushErrorArtifact(task.id, 'Remote rejected push: $reason');
        return ReviewActionFailed('Remote rejected push: $reason');

      case PushError(:final message):
        await _persistPushErrorArtifact(task.id, 'Push failed: $message');
        return ReviewActionFailed('Failed to push branch: $message');
    }
  }

  /// Commits what the agent left uncommitted in the worktree, so the accept delivers everything the review diff showed.
  ///
  /// Returns null when the worktree is clean or its changes are committed.
  Future<ReviewActionFailed?> _commitWorktreeChanges(Task task, String projectDir, String worktreePath) async {
    final statusResult = await _git(projectDir, worktreePath, [
      'status',
      '--porcelain',
      '--untracked-files=all',
    ], action: 'inspect worktree changes');
    if (statusResult.exitCode != 0) {
      return const ReviewActionFailed('Failed to inspect the task worktree before delivery.');
    }

    final hasWorktreeChanges = _stdout(statusResult).trim().isNotEmpty;
    if (hasWorktreeChanges) {
      final addResult = await _git(projectDir, worktreePath, ['add', '-A'], action: 'stage worktree changes');
      if (addResult.exitCode != 0) {
        await _persistPushErrorArtifact(task.id, 'git add failed: ${_stderr(addResult)}');
        return const ReviewActionFailed('Failed to stage worktree changes before delivery.');
      }

      final commitResult = await _git(projectDir, worktreePath, [
        'commit',
        '-m',
        'task(${task.id}): ${task.title}',
      ], action: 'commit worktree changes');
      if (commitResult.exitCode != 0 && !_isNothingToCommit(commitResult)) {
        await _persistPushErrorArtifact(task.id, 'git commit failed: ${_stderr(commitResult)}');
        return const ReviewActionFailed('Failed to commit worktree changes before delivery.');
      }
    }
    return null;
  }

  Future<ReviewResult?> _prepareProjectBranchForPush(Task task, Project project, WorktreeInfo worktreeInfo) async {
    final worktreePath = worktreeInfo.path;
    final projectDir = project.localPath;
    final commitFailure = await _commitWorktreeChanges(task, projectDir, worktreePath);
    if (commitFailure != null) return commitFailure;

    final baseRef = await executionSurfaceBaseRef(
      projectDir: projectDir,
      defaultBranch: project.defaultBranch,
      processRunner: _runGit,
    );
    final diffResult = await _git(projectDir, worktreePath, [
      'diff',
      '--quiet',
      '$baseRef...HEAD',
    ], action: 'verify publish diff');
    if (diffResult.exitCode > 1) {
      await _persistPushErrorArtifact(task.id, 'git diff verification failed: ${_stderr(diffResult)}');
      return const ReviewActionFailed('Failed to verify branch changes before publish.');
    }
    if (diffResult.exitCode == 0) {
      await _persistPushErrorArtifact(task.id, 'No committed changes to publish on ${worktreeInfo.branch}.');
      return const ReviewActionFailed('No committed changes to publish.');
    }

    return null;
  }

  /// Runs [arguments] in [worktreePath] of [projectDir] through the
  /// host-worktree authority; a [TamperedWorktreeException] propagates.
  Future<ProcessResult> _git(
    String projectDir,
    String worktreePath,
    List<String> arguments, {
    required String action,
  }) async {
    try {
      return await runHostWorktreeGit(arguments, projectDir: projectDir, worktreePath: worktreePath, runner: _runGit);
    } on ProcessException catch (error, stackTrace) {
      _log.warning('Failed to $action in $worktreePath', error, stackTrace);
      return ProcessResult(0, 128, '', error.message);
    }
  }

  bool _isNothingToCommit(ProcessResult result) {
    final output = '${_stdout(result)}\n${_stderr(result)}'.toLowerCase();
    return output.contains('nothing to commit') || output.contains('working tree clean');
  }

  String _stdout(ProcessResult result) => result.stdout as String? ?? '';
  String _stderr(ProcessResult result) => result.stderr as String? ?? '';

  /// Stores a PR URL, branch name, or instruction artifact after a successful push.
  ///
  /// An artifact an earlier attempt stored is kept as is, so a retried accept requests no second pull request.
  Future<ReviewResult?> _handlePostPushArtifact(
    String taskId,
    Project project,
    String branch,
    Task task,
    Map<String, Object?> intent,
  ) async {
    final prCreator = _prCreator;
    final githubPr = project.pr.strategy == PrStrategy.githubPr && prCreator != null;
    final artifactName = githubPr ? 'Pull Request' : 'Branch';
    final stored = await _tasks.listArtifacts(taskId);
    if (stored.any((artifact) => artifact.kind == ArtifactKind.pr && artifact.name == artifactName)) return null;

    if (githubPr) {
      await _tasks.requireExecutionAuthority(task);
      final repo = GitHubRepositoryRef.tryParse(project.remoteUrl);
      if (_tasks.effects != null && repo == null) return const ReviewActionFailed('Unverified GitHub project');
      final claim = await _tasks.effects?.claim(
        task,
        'pr',
        'https://github.com/${repo!.owner}/${repo.name}/pull/:$branch:${project.defaultBranch}',
        intent: intent,
      );
      String? created;
      final prResult = await prCreator.create(
        project: project,
        task: task,
        branch: branch,
        onCreated: claim == null
            ? null
            : (url) async {
                await _tasks.effects!.confirm(claim, url);
                created = url;
              },
        base: project.defaultBranch,
      );
      switch (prResult) {
        case PrCreated(:final url):
          await _persistPrArtifact(taskId, artifactName, ArtifactKind.pr, url, isFilePath: false);
          return null;
        case PrCreationFailed(:final error, :final details):
          if (created case final url?) {
            await _persistPrArtifact(taskId, artifactName, ArtifactKind.pr, url, isFilePath: false);
            return null;
          }
          final content = 'PR creation failed: $error\n$details';
          await _persistPrArtifact(taskId, 'PR Creation Error', ArtifactKind.pr, content, isFilePath: true);
          return ReviewActionFailed('Pull request creation failed: $error');
      }
    } else {
      // branch-only strategy or no prCreator: store branch name.
      await _persistPrArtifact(taskId, artifactName, ArtifactKind.pr, branch, isFilePath: false);
      return null;
    }
  }

  Future<void> _persistPushErrorArtifact(String taskId, String errorDetails) async {
    if (_dataDir == null) return;
    await _persistArtifact(
      taskId,
      name: 'Push Error',
      kind: ArtifactKind.data,
      content: errorDetails,
      filename: 'push-error.txt',
      failureLabel: 'push error artifact',
    );
  }

  Future<void> _persistPrArtifact(
    String taskId,
    String name,
    ArtifactKind kind,
    String content, {
    required bool isFilePath,
  }) => _persistArtifact(
    taskId,
    name: name,
    kind: kind,
    content: content,
    filename: isFilePath ? '${name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-')}.txt' : null,
    failureLabel: 'PR artifact "$name"',
  );

  Future<void> _completeChannelRevision(Task task, String feedback) async {
    var status = TaskStatus.review;
    try {
      final deliver = _pushBackFeedbackDelivery;
      if (deliver == null) throw StateError('Channel execution unavailable');
      await deliver(task: task, feedback: feedback);
    } catch (error) {
      _log.warning('Failed to deliver push-back feedback for task ${task.id} (${error.runtimeType})');
      status = TaskStatus.interrupted;
    }
    try {
      if ((await _tasks.get(task.id))?.version == task.version) await _tasks.finishRevision(task, status);
    } catch (error) {
      _log.warning('Could not settle push-back for task ${task.id} (${error.runtimeType})');
    }
  }

  Future<T> _withTaskLock<T>(String taskId, Future<T> Function() action) async {
    final previous = _reviewLocks[taskId];
    final completer = Completer<void>();
    _reviewLocks[taskId] = completer.future;

    try {
      if (previous != null) {
        await previous;
      }
      return await action();
    } finally {
      if (!completer.isCompleted) {
        completer.complete();
      }
      if (identical(_reviewLocks[taskId], completer.future)) {
        final removedLock = _reviewLocks.remove(taskId);
        assert(removedLock == completer.future);
      }
    }
  }

  Future<void> _persistArtifact(
    String taskId, {
    required String name,
    required ArtifactKind kind,
    required String content,
    required String failureLabel,
    String? filename,
  }) async {
    try {
      var path = content;
      if (filename != null) {
        if (_dataDir == null) {
          _log.warning('Cannot persist PR artifact: dataDir not set');
          return;
        }
        final directory = Directory('$_dataDir/tasks/$taskId/artifacts');
        await directory.create(recursive: true);
        final file = File('${directory.path}/$filename');
        await file.writeAsString(content);
        path = file.path;
      }
      await _tasks.addArtifact(id: const Uuid().v4(), taskId: taskId, name: name, kind: kind, path: path);
    } catch (error) {
      _log.warning('Failed to persist $failureLabel for task $taskId: $error');
    }
  }

  Future<void> _persistConflictArtifact(String taskId, MergeConflict conflict) async {
    if (_dataDir == null) return;
    await _persistArtifact(
      taskId,
      name: 'conflict.json',
      kind: ArtifactKind.data,
      content: jsonEncode(conflict.toJson()),
      filename: 'conflict.json',
      failureLabel: 'conflict artifact',
    );
  }

  String _displayAction(String action) => action == 'push_back' ? 'push back' : action;

  Future<Project?> _cleanupProjectForTask(Task task) async {
    final projectId = taskProjectId(task);
    if (projectId == null || projectId == '_local') {
      return null;
    }
    return _projectService?.get(projectId);
  }

  String _shortTaskId(String taskId) {
    final normalizedTaskId = taskId.replaceAll('-', '');
    if (normalizedTaskId.length <= 6) {
      return normalizedTaskId;
    }
    return normalizedTaskId.substring(0, 6);
  }
}
