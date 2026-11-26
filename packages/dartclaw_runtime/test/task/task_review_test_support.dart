import 'dart:io';

// Shared support doubles for the task-review suites (the task_review_service
// unit tests and the channel-review integration test). These git-port and
// worktree collaborators are dartclaw_runtime-owned, so they live package-local
// rather than in the dartclaw_testing barrel.
//
// The trio MergeExecutor/WorktreeManager/TaskFileGuard travels together across
// the review tests; RemotePushService/PrCreator round out the project-backed
// review path.
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart'
    show ReviewFeedback, ReviewFeedbackFilter, ReviewFeedbackRepository, Task, TaskStatus;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowPullRequest;
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show
        MergeExecutor,
        MergeResult,
        MergeStrategy,
        PrCreationResult,
        PrCreator,
        PushResult,
        RemotePushService,
        TaskFileGuard,
        TaskService,
        WorktreeManager;

/// Records [merge] invocations and returns a pre-configured [result].
class RecordingMergeExecutor extends MergeExecutor {
  new({required this.result, super.projectDir = '.'});

  final MergeResult result;
  int callCount = 0;

  @override
  Future<MergeResult> merge({
    required String branch,
    required String baseRef,
    required String taskId,
    required String taskTitle,
    String? expectedBaseSha,
    MergeStrategy? strategy,
  }) async {
    callCount += 1;
    return result;
  }
}

/// Records the task ids (and their project ids) whose worktrees were cleaned up.
class RecordingWorktreeManager extends WorktreeManager {
  new() : super(dataDir: '/tmp', projectDir: '/tmp');

  final List<String> cleanedTaskIds = [];
  final List<String?> cleanedProjectIds = [];
  final List<bool> forceDeleteBranches = [];

  @override
  Future<void> cleanup(String taskId, {Project? project, bool forceDeleteBranch = false}) async {
    cleanedTaskIds.add(taskId);
    cleanedProjectIds.add(project?.id);
    forceDeleteBranches.add(forceDeleteBranch);
  }
}

/// Records the task ids deregistered from the file-access guard while preserving
/// the real guard's deregistration behaviour.
class RecordingTaskFileGuard extends TaskFileGuard {
  final List<String> deregisteredTaskIds = [];

  @override
  void deregister(String taskId) {
    deregisteredTaskIds.add(taskId);
    super.deregister(taskId);
  }
}

/// Records [push] calls and returns a pre-configured [result].
class FakeRemotePushService extends RemotePushService {
  new({required this.result});

  final PushResult result;
  int callCount = 0;

  @override
  Future<PushResult> push({
    required Project project,
    required String branch,
    String? sourceRevision,
    String? expectedDestination,
  }) async {
    callCount++;
    return result;
  }
}

/// Records [create] calls and returns a pre-configured [result].
class FakePrCreator extends PrCreator {
  new({required this.result});

  final PrCreationResult result;
  int callCount = 0;

  @override
  Future<PrCreationResult> create({
    required Project project,
    required Task task,
    required String branch,
    String? notes,
    WorkflowPullRequest? pullRequest,
  }) async {
    callCount++;
    return result;
  }
}

Future<File> installMarkerGitHook(
  String worktreePath, {
  String hooksPath = '.husky',
  String hookName = 'pre-commit',
}) async {
  final hook = File('$worktreePath/$hooksPath/$hookName')..parent.createSync(recursive: true);
  hook.writeAsStringSync('#!/bin/sh\nprintf ran > $hookName-ran\n');
  final mode = await Process.run('chmod', ['+x', hook.path]);
  if (mode.exitCode != 0) throw StateError('Cannot make fixture hook executable: ${mode.stderr}');
  final config = await runGit(['config', 'core.hooksPath', hooksPath], workingDirectory: worktreePath);
  if (config.exitCode != 0) throw StateError('Cannot configure fixture hook: ${config.stderr}');
  return File('$worktreePath/$hookName-ran');
}

/// Records the feedback each review-triggered transition receives (any trigger but the executor's `system`), and
/// fails the next [failures] of them as an unwritable feedback row would.
class FeedbackRecordingTaskService extends TaskService {
  new(super.repo);

  final List<ReviewFeedback?> handed = [];
  final List<DateTime?> handedAt = [];
  int failures = 0;

  @override
  Future<Task> transition(
    String taskId,
    TaskStatus newStatus, {
    DateTime? now,
    Map<String, dynamic>? configJson,
    String trigger = 'system',
    ReviewFeedback? feedback,
  }) async {
    if (trigger != 'system') {
      handed.add(feedback);
      handedAt.add(now);
      if (failures > 0) {
        failures--;
        throw Exception('review_feedback is unavailable');
      }
    }
    return super.transition(taskId, newStatus, now: now, configJson: configJson, trigger: trigger, feedback: feedback);
  }
}

/// A feedback record that keeps each appended row and each listing request in memory; [failAppends] makes every
/// append throw, as an unwritable table does.
final class RecordingReviewFeedbackRepository implements ReviewFeedbackRepository {
  final appended = <ReviewFeedback>[];
  final listed = <({ReviewFeedbackFilter filter, int limit, int offset})>[];
  List<ReviewFeedback> rows = const [];
  bool failAppends = false;

  @override
  Future<void> append(ReviewFeedback feedback) async {
    if (failAppends) throw Exception('review_feedback is unavailable');
    appended.add(feedback);
  }

  @override
  Future<List<ReviewFeedback>> list(ReviewFeedbackFilter filter, {int limit = 50, int offset = 0}) async {
    listed.add((filter: filter, limit: limit, offset: offset));
    return rows.skip(offset).take(limit).toList();
  }
}
