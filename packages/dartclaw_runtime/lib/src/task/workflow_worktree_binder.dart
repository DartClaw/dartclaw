import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowRunRepository, WorkflowTaskBindingCoordinator, WorkflowWorktreeBinding, resolveIntegrationBranchName;
import 'package:path/path.dart' as p;

import 'task_budget_policy.dart';
import 'task_config_view.dart';
import 'worktree_manager.dart';

/// Reports a worktree-binding failure for a workflow-owned [Task].
typedef WorkflowWorktreeFailureHandler = Future<void> Function(
  Task task, {
  required String errorSummary,
  required TaskFailureKind kind,
  required bool retryable,
});

const _workflowWorktreeTokenLength = 16;

/// Binds workflow-owned tasks to their shared or inline worktrees.
final class WorkflowWorktreeBinder implements WorkflowTaskBindingCoordinator {
  new({
    required WorktreeManager? worktreeManager,
    required WorkflowRunRepository? workflowRunRepository,
    required WorkflowWorktreeFailureHandler failTask,
  }) : _worktreeManager = worktreeManager,
       _workflowRunRepository = workflowRunRepository,
       _failTask = failTask;

  final WorktreeManager? _worktreeManager;
  final WorkflowRunRepository? _workflowRunRepository;
  final WorkflowWorktreeFailureHandler _failTask;
  final Map<String, WorktreeInfo> _workflowSharedWorktrees = {};
  final Map<String, WorkflowWorktreeBinding> _workflowSharedWorktreeBindings = {};
  final Map<String, Completer<WorktreeInfo>> _workflowSharedWorktreeWaiters = {};
  final Set<String> _workflowInlineBranchKeys = <String>{};

  @override
  void hydrate(WorkflowWorktreeBinding binding) {
    _workflowSharedWorktreeBindings[binding.key] = binding;
    _workflowSharedWorktrees[binding.key] = WorktreeInfo(
      path: binding.path,
      branch: binding.branch,
      createdAt: DateTime.now(),
    );
  }

  String? workflowWorkspaceDir(Task task) => task.agentExecution?.workspaceDir;

  Future<String?> workflowOwnedWorktreeKey(Task task) async {
    final workflowStepExecution = task.workflowStepExecution;
    final workflowRunId = workflowStepExecution?.workflowRunId;
    if (workflowRunId == null || workflowRunId.isEmpty) return null;
    final strategy = await workflowGitWorktreeMode(task);
    if (strategy == 'shared') return WorkflowWorktreeBinding.keyFor(workflowRunId);
    if (strategy == 'per-map-item') {
      final iterIndex = workflowStepExecution?.mapIterationIndex;
      return WorkflowWorktreeBinding.keyFor(workflowRunId, mapIterationIndex: iterIndex is int ? iterIndex : null);
    }
    return null;
  }

  Future<String?> workflowOwnedWorktreeTaskId(Task task) async {
    final workflowStepExecution = task.workflowStepExecution;
    final workflowRunId = workflowStepExecution?.workflowRunId;
    if (workflowRunId == null || workflowRunId.isEmpty) return null;
    final strategy = await workflowGitWorktreeMode(task);
    final token = _workflowRunToken(workflowRunId);
    if (strategy == 'shared') return 'wf-$token';
    if (strategy == 'per-map-item') {
      final iterIndex = workflowStepExecution?.mapIterationIndex;
      if (iterIndex is int) return 'wf-$token-map-$iterIndex';
      return 'wf-$token';
    }
    return null;
  }

  Future<bool> workflowMapIterationOwnsBranch(Task task) async {
    if (await workflowGitWorktreeMode(task) != 'per-map-item') return false;
    return task.workflowStepExecution?.mapIterationIndex is int;
  }

  Future<String?> workflowGitWorktreeMode(Task task) async {
    final raw = task.workflowStepExecution?.git?['worktree'];
    return raw is String ? raw.trim() : null;
  }

  Future<bool> usesInlineProjectCheckout(Task task) async => await workflowGitWorktreeMode(task) == 'inline';

  Future<WorktreeInfo> resolveWorkflowSharedWorktree(
    Task task, {
    required String workflowWorktreeKey,
    required String workflowWorktreeTaskId,
    required Project? project,
    required bool createBranch,
    required String? baseRef,
  }) => _resolve(
    workflowWorktreeKey,
    workflowRunId: task.workflowRunId,
    worktreeTaskId: workflowWorktreeTaskId,
    project: project,
    createBranch: createBranch,
    baseRef: baseRef,
    existingWorktreeJson: task.worktreeJson,
  );

  /// The path of [binding]'s worktree, created again when its directory is gone.
  ///
  /// For a step no task runs, so [resolveWorkflowSharedWorktree] cannot serve it.
  Future<String> restore(WorkflowWorktreeBinding binding, {required Project? project, required String? baseRef}) async {
    if (!_workflowSharedWorktrees.containsKey(binding.key)) hydrate(binding);
    final info = await _resolve(
      binding.key,
      workflowRunId: binding.workflowRunId,
      worktreeTaskId: p.basename(binding.path),
      project: project,
      createBranch: binding.key != WorkflowWorktreeBinding.keyFor(binding.workflowRunId),
      baseRef: baseRef,
    );
    return info.path;
  }

  Future<WorktreeInfo> _resolve(
    String key, {
    required String? workflowRunId,
    required String worktreeTaskId,
    required Project? project,
    required bool createBranch,
    required String? baseRef,
    Map<String, dynamic>? existingWorktreeJson,
  }) async {
    _assertWorkflowSharedBindingMatch(workflowRunId, key);
    // Before the look at the path: Git makes the directory first and fills it after.
    final pending = _workflowSharedWorktreeWaiters[key];
    if (pending != null) {
      final info = await pending.future;
      _assertWorkflowSharedBindingMatch(workflowRunId, key);
      return info;
    }
    final existing = _presentWorktree(key);
    if (existing != null) return existing;

    final completer = Completer<WorktreeInfo>();
    _workflowSharedWorktreeWaiters[key] = completer;
    unawaited(completer.future.then<void>((_) {}, onError: (_, _) {}));

    try {
      final worktreeManager = _worktreeManager;
      if (worktreeManager == null) {
        throw StateError('Workflow-owned worktree requested without a WorktreeManager');
      }
      final worktreeProject = (project != null && project.id != '_local') ? project : null;
      final recordedBranch = _workflowSharedWorktrees[key]?.branch;
      // Cleanup removes a failed run's worktree and keeps the branch that holds its commits, so the branch is where the
      // work goes on. It deletes the branch only when nothing would be lost, and then the original base ref serves.
      final continues =
          recordedBranch != null &&
          await _localBranchExists(recordedBranch, projectDir: worktreeManager.projectDirFor(worktreeProject));
      final ref = continues ? recordedBranch : baseRef;
      final created = await worktreeManager.create(
        worktreeTaskId,
        project: worktreeProject,
        baseRef: ref,
        createBranch: createBranch && !continues,
        // Promotion and delivery read the integration branch, so its worktree must never stand on another one.
        ownBranchWhenHeld: !_isIntegrationBranch(ref, workflowRunId),
        existingWorktreeJson: existingWorktreeJson,
      );
      await _persistWorkflowSharedWorktreeBinding(workflowRunId, key, created);
      _workflowSharedWorktrees[key] = created;
      completer.complete(created);
      return created;
    } catch (error, stackTrace) {
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
      rethrow;
    } finally {
      _workflowSharedWorktreeWaiters.remove(key);
    }
  }

  /// The known worktree of [key], unless nothing is left at its path. Whatever stands there counts, a directory an agent
  /// tampered with included: host Git refuses that one, and recreating it would hide the tampering.
  WorktreeInfo? _presentWorktree(String key) {
    final known = _workflowSharedWorktrees[key];
    if (known == null) return null;
    final gone = FileSystemEntity.typeSync(known.path, followLinks: false) == FileSystemEntityType.notFound;
    return gone ? null : known;
  }

  Future<bool> _localBranchExists(String branch, {required String projectDir}) async {
    final result = await runGit([
      'show-ref',
      '--verify',
      '--quiet',
      'refs/heads/$branch',
    ], workingDirectory: projectDir);
    return result.exitCode == 0;
  }

  bool _isIntegrationBranch(String? ref, String? workflowRunId) =>
      workflowRunId != null &&
      [true, false].any((perMapItem) => resolveIntegrationBranchName(workflowRunId, perMapItem: perMapItem) == ref);

  Future<bool> ensureInlineWorkflowBranchCheckedOut(Task task, Project project, String branch) async {
    final key = '${project.id}:$branch';
    final isWorkflow = TaskConfigView(task).isWorkflowOrchestrated;
    final currentHead = await currentSymbolicHead(project.localPath, noSystemConfig: isWorkflow);
    if (currentHead == branch) {
      _workflowInlineBranchKeys.add(key);
      return true;
    }

    final status = await runGit(
      ['status', '--porcelain'],
      workingDirectory: project.localPath,
      noSystemConfig: isWorkflow,
    );
    if (status.exitCode != 0) {
      await _failTask(
        task,
        kind: TaskFailureReason.worktreeBinding,
        errorSummary: 'Failed to inspect project "${project.name}" before inline workflow checkout.',
        retryable: false,
      );
      return false;
    }
    final statusOutput = (status.stdout as String).trim();
    if (statusOutput.isNotEmpty && !_workflowInlineBranchKeys.contains(key)) {
      final dirtyEntries = statusOutput.split('\n').where((line) => line.trim().isNotEmpty).take(8).join(', ');
      final moreCount = statusOutput.split('\n').where((line) => line.trim().isNotEmpty).length - 8;
      final dirtySummary = moreCount > 0 ? '$dirtyEntries (+$moreCount more)' : dirtyEntries;
      await _failTask(
        task,
        kind: TaskFailureReason.worktreeBinding,
        errorSummary:
            'Workflow inline mode requires a clean checkout before switching project "${project.name}" '
            'to branch "$branch". Dirty entries: $dirtySummary',
        retryable: false,
      );
      return false;
    }

    // Workflow-orchestrated checkouts are automation-owned; a plain task
    // checkout is user-visible git in the operator's own working tree.
    final checkout = await runGit(
      ['checkout', branch],
      workingDirectory: project.localPath,
      noSystemConfig: isWorkflow,
    );
    if (checkout.exitCode != 0) {
      final stderr = (checkout.stderr as String).trim();
      final stdout = (checkout.stdout as String).trim();
      final detail = stderr.isNotEmpty ? stderr : stdout;
      await _failTask(
        task,
        kind: TaskFailureReason.worktreeBinding,
        errorSummary: 'Failed to switch project "${project.name}" to workflow branch "$branch": $detail',
        retryable: false,
      );
      return false;
    }

    _workflowInlineBranchKeys.add(key);
    return true;
  }

  Future<String?> currentSymbolicHead(String workingDirectory, {bool noSystemConfig = false}) async {
    try {
      final result = await runGit(
        ['symbolic-ref', '--quiet', '--short', 'HEAD'],
        workingDirectory: workingDirectory,
        noSystemConfig: noSystemConfig,
      );
      if (result.exitCode != 0) return null;
      final stdout = (result.stdout as String).trim();
      return stdout.isEmpty ? null : stdout;
    } catch (_) {
      return null; // git not available or working directory absent — return null ref.
    }
  }

  void _assertWorkflowSharedBindingMatch(String? workflowRunId, String workflowWorktreeKey) {
    final binding = _workflowSharedWorktreeBindings[workflowWorktreeKey];
    if (binding == null || workflowRunId == null || workflowRunId.isEmpty) return;
    if (binding.workflowRunId != workflowRunId) {
      throw StateError(
        'Workflow worktree binding run ID mismatch: '
        'persisted ${binding.workflowRunId}, requested $workflowRunId',
      );
    }
  }

  Future<void> _persistWorkflowSharedWorktreeBinding(
    String? workflowRunId,
    String workflowWorktreeKey,
    WorktreeInfo worktreeInfo,
  ) async {
    final repository = _workflowRunRepository;
    if (repository == null || workflowRunId == null || workflowRunId.isEmpty) {
      return;
    }

    final binding = WorkflowWorktreeBinding(
      key: workflowWorktreeKey,
      path: worktreeInfo.path,
      branch: worktreeInfo.branch,
      workflowRunId: workflowRunId,
    );
    await repository.setWorktreeBinding(workflowRunId, binding);
    _workflowSharedWorktreeBindings[workflowWorktreeKey] = binding;
  }
}

String _workflowRunToken(String workflowRunId) {
  final digest = sha256.convert(utf8.encode(workflowRunId)).toString();
  return digest.substring(0, _workflowWorktreeTokenLength);
}
