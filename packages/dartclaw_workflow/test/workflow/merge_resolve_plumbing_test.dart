// Component tests for the S60 merge-resolve retry loop plumbing.
//
// Covers: happy path (retry-then-success), max-attempts exhaustion with
// escalation:fail, enabled:false byte-identity, crash recovery artifact
// (BPC-20), cancellation mid-attempt, cleanup failure handling, and
// artifact filename scoping (CRITICAL 3).
@Tags(['component'])
library;

import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowGitWorktreeMode, WorkflowTaskType;

import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show MergeResolveConfig, MergeResolveEscalation, WorkflowGitStrategy, WorkflowGitWorktreeStrategy;
import 'package:path/path.dart' as p;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        MergeResolveAttemptArtifact,
        TaskArtifact,
        TaskStatus,
        TaskStatusChangedEvent,
        WorkflowContext,
        WorkflowDefinition,
        WorkflowGitPromotionConflict,
        WorkflowGitPromotionError,
        WorkflowGitPromotionSuccess,
        WorkflowRun,
        WorkflowStep;
import 'package:test/test.dart';

import 'workflow_executor_test_support.dart';

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// Returns a WorkflowDefinition with a foreach controller + child step and merge-resolve enabled.
///
/// The controller step (type:'foreach') routes through _executeForeachStep which
/// contains the merge-resolve retry loop. Plain mapOver steps use _executeMapStep
/// which does not have merge-resolve wired.
WorkflowDefinition _mergeResolveDef({
  int maxAttempts = 2,
  MergeResolveEscalation escalation = MergeResolveEscalation.fail,
  WorkflowGitWorktreeMode worktreeMode = WorkflowGitWorktreeMode.perMapItem,
  Object? maxParallel = 1,
}) {
  return WorkflowDefinition(
    name: 'mr-test',
    description: 'merge-resolve plumbing test',
    project: '{{PROJECT}}',
    gitStrategy: WorkflowGitStrategy(
      integrationBranch: true,
      worktree: WorkflowGitWorktreeStrategy(mode: worktreeMode),
      promotion: 'merge',
      mergeResolve: MergeResolveConfig(
        enabled: true,
        maxAttempts: maxAttempts,
        escalation: escalation,
        tokenCeiling: 10000,
      ),
    ),
    steps: [
      WorkflowStep(
        id: 'stories-pipeline',
        name: 'Stories Pipeline',
        taskType: WorkflowTaskType.foreach,
        mapOver: 'stories',
        foreachSteps: const ['impl'],
        maxParallel: maxParallel,
      ),
      const WorkflowStep(id: 'impl', name: 'Implement', prompts: ['Implement {{map.item.id}}']),
    ],
  );
}

/// Builds a workflow-context assistant message payload with merge-resolve outputs.
///
/// A null [outcome] or an empty [errorMessage] omits that key entirely,
/// standing in for a skill turn that never stated it. A stated JSON `null` is a
/// different case — spread the result and set the key explicitly.
Map<String, dynamic> _mergeResolveOutputs({
  String? outcome = 'resolved',
  String summary = 'resolved conflicts',
  String errorMessage = '',
}) => <String, dynamic>{
  'merge_resolve.outcome': ?outcome,
  'merge_resolve.resolution_summary': summary,
  if (errorMessage.isNotEmpty) 'merge_resolve.error_message': errorMessage,
};

/// Runs one merge-resolve attempt whose skill task returns [outputs], and
/// returns the attempt artifact the coordinator persisted for it.
///
/// Promotion always re-conflicts, so every outcome value reaches the artifact
/// through the same path and the assertions differ only in what was declared.
Future<MergeResolveAttemptArtifact> _runSingleAttempt(
  WorkflowExecutorHarness h, {
  required String runId,
  required Map<String, dynamic> outputs,
}) async {
  final def = _mergeResolveDef(maxAttempts: 1, escalation: MergeResolveEscalation.fail);
  final run = WorkflowRun(
    id: runId,
    definitionName: def.name,
    status: WorkflowRunStatus.running,
    startedAt: DateTime.now(),
    updatedAt: DateTime.now(),
    variablesJson: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
    definitionJson: def.toJson(),
  );
  await h.repository.insert(run);
  final context = WorkflowContext(
    data: {
      'stories': [
        {'id': 'S01'},
      ],
    },
    variables: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
  );

  String? storyTaskId;
  final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((e) async {
    await Future<void>.delayed(Duration.zero);
    final task = await h.taskService.get(e.taskId);
    if (task != null && task.configJson.containsKey('_workflowMergeResolveEnv')) {
      await h.completeTaskWithOutcome(e.taskId, outputs: outputs);
      return;
    }
    storyTaskId = e.taskId;
    await _bindWorktree(h, e.taskId, h.tempDir.path);
    await h.completeTask(e.taskId);
  });

  final executor = h.makeExecutor(
    turnAdapter: standardTurnAdapter(
      turnId: 'turn-$runId',
      integrationBranch: 'dartclaw/integration',
      promoteWorkflowBranch: ({
        required runId,
        required projectId,
        required branch,
        required integrationBranch,
        required strategy,
        String? storyId,
      }) async => const WorkflowGitPromotionConflict(conflictingFiles: ['lib/foo.dart'], details: 'conflict'),
      captureWorkflowBranchSha: ({required projectId, required branch}) async => 'sha-$runId',
      captureAndCleanWorktreeForRetry: ({required projectId, required branch, preAttemptSha}) async =>
          (sha: 'sha-$runId', isDirty: false, cleanupError: null),
    ),
  );

  await executor.execute(run, def, context);
  await sub.cancel();

  final artifacts = storyTaskId != null ? await h.taskRepository.listArtifactsByTask(storyTaskId!) : <TaskArtifact>[];
  final mrArtifacts = artifacts.where((a) => a.name.startsWith('merge_resolve_iter_')).toList();
  expect(mrArtifacts, hasLength(1), reason: 'exactly one attempt artifact must be written');
  final decoded = jsonDecode(await File(mrArtifacts.single.path).readAsString()) as Map<String, dynamic>;
  return MergeResolveAttemptArtifact.fromJson(decoded);
}

/// Completes every queued task until the test ends: a merge-resolve attempt with [resolver] as its outputs, any other
/// with a worktree of its own.
void _completeTasks(WorkflowExecutorHarness h, {required Map<String, dynamic> resolver, void Function()? onResolver}) {
  final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((e) async {
    await Future<void>.delayed(Duration.zero);
    final task = await h.taskService.get(e.taskId);
    if (task != null && task.configJson.containsKey('_workflowMergeResolveEnv')) {
      onResolver?.call();
      await h.completeTaskWithOutcome(e.taskId, outputs: resolver);
      return;
    }
    await _bindWorktree(h, e.taskId, h.tempDir.path);
    await h.completeTask(e.taskId);
  });
  addTearDown(sub.cancel);
}

/// Sets worktreeJson on [taskId] to simulate a per-map-item worktree binding.
Future<void> _bindWorktree(WorkflowExecutorHarness h, String taskId, String tempDirPath) async {
  await h.taskService.updateFields(
    taskId,
    worktreeJson: {
      'path': p.join(tempDirPath, 'worktrees', taskId),
      'branch': 'story-$taskId',
      'createdAt': DateTime.now().toIso8601String(),
    },
  );
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  final h = WorkflowExecutorHarness();
  setUp(h.setUp);
  tearDown(h.tearDown);

  // ---------------------------------------------------------------------------
  // BPC-31: enabled:false is byte-identical to pre-feature behavior
  // ---------------------------------------------------------------------------

  test('enabled:false — no merge-resolve tasks fired on conflict', () async {
    final def = WorkflowDefinition(
      name: 'mr-disabled',
      description: 'disabled merge resolve',
      project: '{{PROJECT}}',
      gitStrategy: const WorkflowGitStrategy(
        integrationBranch: true,
        worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.perMapItem),
        promotion: 'squash',
        mergeResolve: MergeResolveConfig(enabled: false),
      ),
      steps: const [
        WorkflowStep(
          id: 'stories-pipeline',
          name: 'Stories Pipeline',
          taskType: WorkflowTaskType.foreach,
          mapOver: 'stories',
          foreachSteps: ['impl'],
          maxParallel: 1,
        ),
        WorkflowStep(id: 'impl', name: 'Implement', prompts: ['Implement {{map.item.id}}']),
      ],
    );

    final run = WorkflowRun(
      id: 'run-disabled',
      definitionName: def.name,
      status: WorkflowRunStatus.running,
      startedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      variablesJson: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
      definitionJson: def.toJson(),
    );
    await h.repository.insert(run);
    final context = WorkflowContext(
      data: {
        'stories': [
          {'id': 'S01'},
        ],
      },
      variables: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
    );

    var taskCount = 0;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      taskCount++;
      await _bindWorktree(h, e.taskId, h.tempDir.path);
      await Future<void>.delayed(Duration.zero);
      await h.completeTask(e.taskId);
    });

    final executor = h.makeExecutor(
      turnAdapter: standardTurnAdapter(
        turnId: 'turn-0',
        integrationBranch: 'dartclaw/integration',
        promoteWorkflowBranch: ({
          required runId,
          required projectId,
          required branch,
          required integrationBranch,
          required strategy,
          String? storyId,
        }) async => const WorkflowGitPromotionConflict(conflictingFiles: ['lib/foo.dart'], details: 'conflict'),
      ),
    );

    await executor.execute(run, def, context);
    await sub.cancel();

    // Only the story task fires — no merge-resolve re-attempt tasks.
    expect(taskCount, equals(1));
    final finalRun = await h.repository.getById(run.id);
    expect(finalRun?.status, equals(WorkflowRunStatus.failed));
  });

  // ---------------------------------------------------------------------------
  // Happy path: conflict → merge-resolve task → resolved → success
  // ---------------------------------------------------------------------------

  test('retry-then-success — one conflict, one merge-resolve task, promotion succeeds', () async {
    final def = _mergeResolveDef(maxAttempts: 2);
    final run = WorkflowRun(
      id: 'run-happy',
      definitionName: def.name,
      status: WorkflowRunStatus.running,
      startedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      variablesJson: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
      definitionJson: def.toJson(),
    );
    await h.repository.insert(run);
    final context = WorkflowContext(
      data: {
        'stories': [
          {'id': 'S01'},
        ],
      },
      variables: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
    );

    var taskCount = 0;
    String? firstTaskId;
    String? resolverPrompt;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      taskCount++;
      await Future<void>.delayed(Duration.zero);
      final task = await h.taskService.get(e.taskId);
      if (task != null && task.configJson.containsKey('_workflowMergeResolveEnv')) {
        // Merge-resolve skill task — inject resolved outcome.
        resolverPrompt = task.description;
        await h.completeTaskWithOutcome(e.taskId, outputs: _mergeResolveOutputs(outcome: 'resolved'));
        return;
      }
      // Story task — bind worktree.
      firstTaskId = e.taskId;
      await _bindWorktree(h, e.taskId, h.tempDir.path);
      await h.completeTask(e.taskId);
    });

    bool firstPromotion = true;
    final executor = h.makeExecutor(
      turnAdapter: standardTurnAdapter(
        turnId: 'turn-happy',
        integrationBranch: 'dartclaw/integration',
        promoteWorkflowBranch:
            ({
              required runId,
              required projectId,
              required branch,
              required integrationBranch,
              required strategy,
              String? storyId,
            }) async {
              if (firstPromotion) {
                firstPromotion = false;
                return const WorkflowGitPromotionConflict(conflictingFiles: ['lib/foo.dart'], details: 'conflict');
              }
              return const WorkflowGitPromotionSuccess(commitSha: 'abc123');
            },
        captureWorkflowBranchSha: ({required projectId, required branch}) async => 'sha001',
        captureAndCleanWorktreeForRetry: ({required projectId, required branch, preAttemptSha}) async =>
            (sha: 'sha001', isDirty: false, cleanupError: null),
      ),
    );

    await executor.execute(run, def, context);
    await sub.cancel();

    // 1 story task + 1 merge-resolve skill task.
    expect(taskCount, equals(2));
    expect(
      resolverPrompt,
      allOf(startsWith("Use the 'dartclaw:merge-resolve' skill."), contains('Run dartclaw:merge-resolve')),
    );
    final finalRun = await h.repository.getById(run.id);
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));

    // Artifact written with correct filename scope.
    final artifacts = firstTaskId != null ? await h.taskRepository.listArtifactsByTask(firstTaskId!) : <TaskArtifact>[];
    final mrArtifacts = artifacts.where((a) => a.name.startsWith('merge_resolve_iter_'));
    expect(mrArtifacts, isNotEmpty, reason: 'artifact filename must include iter prefix');
    expect(mrArtifacts.first.name, contains('_iter_'));
    expect(mrArtifacts.first.name, contains('_attempt_'));
    expect(
      p.normalize(mrArtifacts.first.path),
      startsWith(p.join(h.tempDir.path, 'workflows', 'runs', run.id, 'runtime-artifacts', 'merge-resolve')),
      reason: 'merge-resolve attempt artifacts live under workflow runtime state',
    );

    // Verify artifact content.
    final artifactFile = File(mrArtifacts.first.path);
    expect(await artifactFile.exists(), isTrue);
    final artifactJson = jsonDecode(await artifactFile.readAsString()) as Map<String, dynamic>;
    final artifact = MergeResolveAttemptArtifact.fromJson(artifactJson);
    expect(artifact.outcome, equals('resolved'));
    expect(artifact.iterationIndex, equals(0));
    expect(artifact.attemptNumber, equals(1));
    expect(artifact.startedAt, isNotNull, reason: 'started_at must be populated');
    expect(artifact.elapsedMs, isNotNull, reason: 'elapsed_ms must be populated');
  });

  test('auto worktree merge-resolve inherits foreach scope and targets per-map-item worktree', () async {
    final def = _mergeResolveDef(maxAttempts: 2, worktreeMode: WorkflowGitWorktreeMode.auto, maxParallel: 2);
    final run = WorkflowRun(
      id: 'run-auto-mr-worktree',
      definitionName: def.name,
      status: WorkflowRunStatus.running,
      startedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      variablesJson: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
      definitionJson: def.toJson(),
    );
    await h.repository.insert(run);
    final context = WorkflowContext(
      data: {
        'stories': [
          {'id': 'S01'},
        ],
      },
      variables: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
    );

    String? mergeResolveTaskId;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      final task = await h.taskService.get(e.taskId);
      if (task != null && task.configJson.containsKey('_workflowMergeResolveEnv')) {
        mergeResolveTaskId = e.taskId;
        await h.completeTaskWithOutcome(e.taskId, outputs: _mergeResolveOutputs(outcome: 'resolved'));
        return;
      }
      await _bindWorktree(h, e.taskId, h.tempDir.path);
      await h.completeTask(e.taskId);
    });

    var firstPromotion = true;
    final executor = h.makeExecutor(
      turnAdapter: standardTurnAdapter(
        turnId: 'turn-auto-mr-worktree',
        integrationBranch: 'dartclaw/integration',
        promoteWorkflowBranch:
            ({
              required runId,
              required projectId,
              required branch,
              required integrationBranch,
              required strategy,
              String? storyId,
            }) async {
              if (firstPromotion) {
                firstPromotion = false;
                return const WorkflowGitPromotionConflict(conflictingFiles: ['lib/foo.dart'], details: 'conflict');
              }
              return const WorkflowGitPromotionSuccess(commitSha: 'abc123');
            },
        captureWorkflowBranchSha: ({required projectId, required branch}) async => 'sha-auto',
        captureAndCleanWorktreeForRetry: ({required projectId, required branch, preAttemptSha}) async =>
            (sha: 'sha-auto', isDirty: false, cleanupError: null),
      ),
    );

    await executor.execute(run, def, context);
    await sub.cancel();

    expect(mergeResolveTaskId, isNotNull, reason: 'merge-resolve task should have been dispatched');
    final mergeResolveTask = await h.taskService.get(mergeResolveTaskId!);
    expect(mergeResolveTask?.configJson['allowedTools'], ['shell', 'file_read', 'file_write', 'file_edit']);
    expect(mergeResolveTask?.workflowStepExecution?.git?['worktree'], equals('per-map-item'));
    expect(mergeResolveTask?.workflowStepExecution?.mapIterationIndex, equals(0));
  });

  test('auto worktree merge-resolve keeps per-map-item scope for unlimited foreach parallelism', () async {
    final def = _mergeResolveDef(maxAttempts: 2, worktreeMode: WorkflowGitWorktreeMode.auto, maxParallel: 'unlimited');
    final run = WorkflowRun(
      id: 'run-auto-mr-unlimited-worktree',
      definitionName: def.name,
      status: WorkflowRunStatus.running,
      startedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      variablesJson: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
      definitionJson: def.toJson(),
    );
    await h.repository.insert(run);
    final context = WorkflowContext(
      data: {
        'stories': [
          {'id': 'S01'},
        ],
      },
      variables: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
    );

    String? mergeResolveTaskId;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      final task = await h.taskService.get(e.taskId);
      if (task != null && task.configJson.containsKey('_workflowMergeResolveEnv')) {
        mergeResolveTaskId = e.taskId;
        await h.completeTaskWithOutcome(e.taskId, outputs: _mergeResolveOutputs(outcome: 'resolved'));
        return;
      }
      await _bindWorktree(h, e.taskId, h.tempDir.path);
      await h.completeTask(e.taskId);
    });

    var firstPromotion = true;
    final executor = h.makeExecutor(
      turnAdapter: standardTurnAdapter(
        turnId: 'turn-auto-mr-unlimited-worktree',
        integrationBranch: 'dartclaw/integration',
        promoteWorkflowBranch:
            ({
              required runId,
              required projectId,
              required branch,
              required integrationBranch,
              required strategy,
              String? storyId,
            }) async {
              if (firstPromotion) {
                firstPromotion = false;
                return const WorkflowGitPromotionConflict(conflictingFiles: ['lib/foo.dart'], details: 'conflict');
              }
              return const WorkflowGitPromotionSuccess(commitSha: 'abc123');
            },
        captureWorkflowBranchSha: ({required projectId, required branch}) async => 'sha-auto-unlimited',
        captureAndCleanWorktreeForRetry: ({required projectId, required branch, preAttemptSha}) async =>
            (sha: 'sha-auto-unlimited', isDirty: false, cleanupError: null),
      ),
    );

    await executor.execute(run, def, context);
    await sub.cancel();

    expect(mergeResolveTaskId, isNotNull, reason: 'merge-resolve task should have been dispatched');
    final mergeResolveTask = await h.taskService.get(mergeResolveTaskId!);
    expect(mergeResolveTask?.workflowStepExecution?.git?['worktree'], equals('per-map-item'));
    expect(mergeResolveTask?.workflowStepExecution?.mapIterationIndex, equals(0));
  });

  // ---------------------------------------------------------------------------
  // Max attempts exhausted with escalation:fail
  // ---------------------------------------------------------------------------

  test('max_attempts exhausted — escalation:fail returns conflict and persists artifacts per attempt', () async {
    final def = _mergeResolveDef(maxAttempts: 2, escalation: MergeResolveEscalation.fail);
    final run = WorkflowRun(
      id: 'run-exhaust',
      definitionName: def.name,
      status: WorkflowRunStatus.running,
      startedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      variablesJson: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
      definitionJson: def.toJson(),
    );
    await h.repository.insert(run);
    final context = WorkflowContext(
      data: {
        'stories': [
          {'id': 'S01'},
        ],
      },
      variables: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
    );

    var taskCount = 0;
    String? storyTaskId;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      taskCount++;
      await Future<void>.delayed(Duration.zero);
      final task = await h.taskService.get(e.taskId);
      if (task != null && task.configJson.containsKey('_workflowMergeResolveEnv')) {
        await h.completeTaskWithOutcome(
          e.taskId,
          outputs: _mergeResolveOutputs(outcome: 'failed', errorMessage: 'agent gave up'),
        );
        return;
      }
      storyTaskId = e.taskId;
      await _bindWorktree(h, e.taskId, h.tempDir.path);
      await h.completeTask(e.taskId);
    });

    final executor = h.makeExecutor(
      turnAdapter: standardTurnAdapter(
        turnId: 'turn-exhaust',
        integrationBranch: 'dartclaw/integration',
        promoteWorkflowBranch: ({
          required runId,
          required projectId,
          required branch,
          required integrationBranch,
          required strategy,
          String? storyId,
        }) async => const WorkflowGitPromotionConflict(conflictingFiles: ['lib/foo.dart'], details: 'conflict'),
        captureWorkflowBranchSha: ({required projectId, required branch}) async => 'sha-exhaust',
        captureAndCleanWorktreeForRetry: ({required projectId, required branch, preAttemptSha}) async =>
            (sha: 'sha-exhaust', isDirty: false, cleanupError: null),
      ),
    );

    await executor.execute(run, def, context);
    await sub.cancel();

    // 1 story task + 2 merge-resolve tasks (maxAttempts=2).
    expect(taskCount, equals(3));
    final finalRun = await h.repository.getById(run.id);
    expect(finalRun?.status, equals(WorkflowRunStatus.failed));

    // Two artifacts written, one per attempt, each with distinct filename.
    final artifacts = storyTaskId != null ? await h.taskRepository.listArtifactsByTask(storyTaskId!) : <TaskArtifact>[];
    final mrArtifacts = artifacts.where((a) => a.name.startsWith('merge_resolve_iter_')).toList();
    expect(mrArtifacts, hasLength(2), reason: 'one artifact per attempt');
    expect(mrArtifacts.map((a) => a.name).toSet(), hasLength(2), reason: 'artifact names must be unique');
    for (final a in mrArtifacts) {
      expect(a.name, matches(RegExp(r'merge_resolve_iter_\d+_attempt_\d+\.json')));
    }
  });

  test('a resolved attempt whose promotion fails keeps its worktree and starts no other attempt', () async {
    final def = _mergeResolveDef(maxAttempts: 2);
    const variables = {'PROJECT': 'proj1', 'BRANCH': 'main'};
    final run = h.makeRun(def).copyWith(variablesJson: variables);
    await h.repository.insert(run);
    var resolverTasks = 0;
    _completeTasks(h, resolver: _mergeResolveOutputs(), onResolver: () => resolverTasks++);
    var promotions = 0;
    final resets = <String>[];

    await h
        .makeExecutor(
          turnAdapter: standardTurnAdapter(
            integrationBranch: 'dartclaw/integration',
            promoteWorkflowBranch:
                ({
                  required runId,
                  required projectId,
                  required branch,
                  required integrationBranch,
                  required strategy,
                  String? storyId,
                }) async => promotions++ == 0
                ? const WorkflowGitPromotionConflict(conflictingFiles: ['lib/foo.dart'], details: 'conflict')
                : const WorkflowGitPromotionError('Failed to commit workflow worktree changes'),
            captureAndCleanWorktreeForRetry: ({required projectId, required branch, preAttemptSha}) async =>
                (sha: 'sha-1', isDirty: false, cleanupError: null),
            cleanupWorktreeForRetry: ({required projectId, required branch, required preAttemptSha}) async {
              resets.add(preAttemptSha);
              return null;
            },
          ),
        )
        .execute(
          run,
          def,
          WorkflowContext(
            data: {
              'stories': [
                {'id': 'S01'},
              ],
            },
            variables: variables,
          ),
        );

    expect(resets, isEmpty, reason: 'the resolution may be uncommitted, and a reset would discard it');
    expect(resolverTasks, 1);
    final failed = (await h.repository.getById(run.id))!;
    expect(failed.status, WorkflowRunStatus.failed);
    expect(
      (failed.contextJson['data'] as Map).keys.where((key) => '$key'.startsWith('_merge_resolve.')),
      isEmpty,
      reason: 'a retry must not take this attempt for one a restart interrupted',
    );
  });

  test('a retry after a failed attempt cleanup never resets the story to that attempt', () async {
    final def = _mergeResolveDef(maxAttempts: 2);
    const variables = {'PROJECT': 'proj1', 'BRANCH': 'main'};
    final run = h.makeRun(def).copyWith(variablesJson: variables);
    await h.repository.insert(run);
    _completeTasks(
      h,
      resolver: _mergeResolveOutputs(outcome: 'failed', errorMessage: 'no'),
    );
    var head = 'sha-first';
    final resets = <String>[];
    final executor = h.makeExecutor(
      turnAdapter: standardTurnAdapter(
        integrationBranch: 'dartclaw/integration',
        promoteWorkflowBranch: ({
          required runId,
          required projectId,
          required branch,
          required integrationBranch,
          required strategy,
          String? storyId,
        }) async => const WorkflowGitPromotionConflict(conflictingFiles: ['lib/foo.dart'], details: 'conflict'),
        captureAndCleanWorktreeForRetry: ({required projectId, required branch, preAttemptSha}) async =>
            (sha: head, isDirty: false, cleanupError: null),
        cleanupWorktreeForRetry: ({required projectId, required branch, required preAttemptSha}) async {
          resets.add(preAttemptSha);
          return 'reset failed: index.lock exists';
        },
      ),
    );
    final stories = {
      'stories': [
        {'id': 'S01'},
      ],
    };
    await executor.execute(run, def, WorkflowContext(data: {...stories}, variables: variables));
    expect(resets, ['sha-first']);

    // The promotion of the retried story commits the work the failed run kept.
    head = 'sha-retry';
    final failed = (await h.repository.getById(run.id))!;
    final retried = failed.copyWith(status: WorkflowRunStatus.running);
    await h.repository.update(retried);
    final data = {...stories, ...failed.contextJson['data'] as Map<String, dynamic>}
      ..removeWhere((key, _) => key != 'stories' && !key.startsWith('_merge_resolve.'));
    await executor.execute(retried, def, WorkflowContext(data: data, variables: variables));

    expect(resets, ['sha-first', 'sha-retry']);
  });

  // ---------------------------------------------------------------------------
  // Crash recovery — BPC-20 "interrupted by server restart"
  // ---------------------------------------------------------------------------

  test('crash recovery — persists artifact with BPC-20 error message on resume', () async {
    final def = _mergeResolveDef(maxAttempts: 3);

    // Pre-seed context to simulate a crash after attempt 1 — sha is persisted,
    // counter is 1 (meaning attempt 1 was in-flight when server died).
    // The state prefix is '_merge_resolve.<controllerStepId>.<iterIndex>',
    // where controllerStepId is 'stories-pipeline' (the foreach controller).
    final run = WorkflowRun(
      id: 'run-crash',
      definitionName: def.name,
      status: WorkflowRunStatus.running,
      startedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      variablesJson: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
      contextJson: {
        'data': {
          '_merge_resolve.stories-pipeline.0.pre_attempt_sha': 'sha-crash',
          '_merge_resolve.stories-pipeline.0.attempt_counter': 1,
        },
      },
      definitionJson: def.toJson(),
    );
    await h.repository.insert(run);
    final context = WorkflowContext(
      data: {
        'stories': [
          {'id': 'S01'},
        ],
        '_merge_resolve.stories-pipeline.0.pre_attempt_sha': 'sha-crash',
        '_merge_resolve.stories-pipeline.0.attempt_counter': 1,
      },
      variables: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
    );

    String? storyTaskId;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      final task = await h.taskService.get(e.taskId);
      if (task != null && task.configJson.containsKey('_workflowMergeResolveEnv')) {
        await h.completeTaskWithOutcome(e.taskId, outputs: _mergeResolveOutputs(outcome: 'resolved'));
        return;
      }
      storyTaskId = e.taskId;
      await _bindWorktree(h, e.taskId, h.tempDir.path);
      await h.completeTask(e.taskId);
    });

    // First promotion returns conflict to enter the merge-resolve loop.
    // Inside the loop, crash recovery detects the in-flight attempt (counter=1)
    // and writes the crash artifact. Then the merge-resolve skill runs and resolves,
    // and the second promotion call succeeds.
    bool firstPromotion = true;
    final executor = h.makeExecutor(
      turnAdapter: standardTurnAdapter(
        turnId: 'turn-crash',
        integrationBranch: 'dartclaw/integration',
        promoteWorkflowBranch:
            ({
              required runId,
              required projectId,
              required branch,
              required integrationBranch,
              required strategy,
              String? storyId,
            }) async {
              if (firstPromotion) {
                firstPromotion = false;
                return const WorkflowGitPromotionConflict(
                  conflictingFiles: ['lib/crash.dart'],
                  details: 'crash conflict',
                );
              }
              return const WorkflowGitPromotionSuccess(commitSha: 'crash-resolved');
            },
        captureWorkflowBranchSha: ({required projectId, required branch}) async => 'sha-crash',
        captureAndCleanWorktreeForRetry: ({required projectId, required branch, preAttemptSha}) async =>
            (sha: 'sha-crash', isDirty: false, cleanupError: null),
      ),
    );

    await executor.execute(run, def, context);
    await sub.cancel();

    // Crash artifact must exist for attempt 1 (the in-flight one at restart).
    final artifacts = storyTaskId != null ? await h.taskRepository.listArtifactsByTask(storyTaskId!) : <TaskArtifact>[];
    final crashArtifacts = artifacts.where((a) => a.name.startsWith('merge_resolve_iter_0_attempt_1')).toList();
    expect(crashArtifacts, isNotEmpty, reason: 'crash artifact must be written for in-flight attempt');

    final crashArtifactFile = File(crashArtifacts.first.path);
    expect(await crashArtifactFile.exists(), isTrue);
    final decoded = jsonDecode(await crashArtifactFile.readAsString()) as Map<String, dynamic>;
    final crashArtifact = MergeResolveAttemptArtifact.fromJson(decoded);
    expect(crashArtifact.errorMessage, equals('interrupted by server restart'), reason: 'BPC-20 exact string required');
    expect(crashArtifact.outcome, equals('failed'));
  });

  // ---------------------------------------------------------------------------
  // Cancellation mid-attempt
  // ---------------------------------------------------------------------------

  test(
    'cancellation mid-attempt — run fails, no further attempts launched, artifact records outcome=cancelled',
    () async {
      final def = _mergeResolveDef(maxAttempts: 3);
      final run = WorkflowRun(
        id: 'run-cancel',
        definitionName: def.name,
        status: WorkflowRunStatus.running,
        startedAt: DateTime.now(),
        updatedAt: DateTime.now(),
        variablesJson: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
        definitionJson: def.toJson(),
      );
      await h.repository.insert(run);
      final context = WorkflowContext(
        data: {
          'stories': [
            {'id': 'S01'},
          ],
        },
        variables: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
      );

      var taskCount = 0;
      String? storyTaskId;
      final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
        e,
      ) async {
        taskCount++;
        await Future<void>.delayed(Duration.zero);
        final task = await h.taskService.get(e.taskId);
        if (task != null && task.configJson.containsKey('_workflowMergeResolveEnv')) {
          await h.completeTask(e.taskId, status: TaskStatus.cancelled);
        } else {
          storyTaskId = e.taskId;
          await _bindWorktree(h, e.taskId, h.tempDir.path);
          await h.completeTask(e.taskId);
        }
      });

      bool firstPromotion = true;
      final executor = h.makeExecutor(
        turnAdapter: standardTurnAdapter(
          turnId: 'turn-cancel',
          integrationBranch: 'dartclaw/integration',
          promoteWorkflowBranch:
              ({
                required runId,
                required projectId,
                required branch,
                required integrationBranch,
                required strategy,
                String? storyId,
              }) async {
                if (firstPromotion) {
                  firstPromotion = false;
                  return const WorkflowGitPromotionConflict(conflictingFiles: ['lib/foo.dart'], details: 'conflict');
                }
                return const WorkflowGitPromotionSuccess(commitSha: 'should-not-reach');
              },
          captureWorkflowBranchSha: ({required projectId, required branch}) async => 'sha-cancel',
          captureAndCleanWorktreeForRetry: ({required projectId, required branch, preAttemptSha}) async =>
              (sha: 'sha-cancel', isDirty: false, cleanupError: null),
        ),
      );

      await executor.execute(run, def, context);
      await sub.cancel();

      // 1 story task + 1 merge-resolve skill task (cancelled); no further retry.
      expect(taskCount, equals(2));
      final finalRun = await h.repository.getById(run.id);
      expect(finalRun?.status, equals(WorkflowRunStatus.failed));

      // M1 (2026-04-26 gap reviews): the cancelled-task artifact must record
      // `outcome: cancelled` per PRD FR3 + Flow 4. Previously defaulted to
      // 'failed' because cancelled tasks skip output extraction.
      expect(storyTaskId, isNotNull);
      final artifacts = await h.taskRepository.listArtifactsByTask(storyTaskId!);
      final mrArtifacts = artifacts.where((a) => a.name.startsWith('merge_resolve_iter_')).toList();
      expect(mrArtifacts, isNotEmpty, reason: 'merge-resolve attempt artifact must be persisted on cancellation');
      final artifactJson = jsonDecode(await File(mrArtifacts.first.path).readAsString()) as Map<String, dynamic>;
      final artifact = MergeResolveAttemptArtifact.fromJson(artifactJson);
      expect(
        artifact.outcome,
        equals('cancelled'),
        reason: 'M1: cancelled merge-resolve task must produce outcome=cancelled, not failed',
      );
      expect(artifact.errorMessage, equals('cancelled'));
    },
  );

  // ---------------------------------------------------------------------------
  // Pre-attempt cleanup failure — synthetic artifact persisted (HIGH 7)
  // ---------------------------------------------------------------------------

  test('pre-attempt cleanup failure — synthetic artifact with outcome:failed is written', () async {
    final def = _mergeResolveDef(maxAttempts: 2);
    final run = WorkflowRun(
      id: 'run-cleanup-fail',
      definitionName: def.name,
      status: WorkflowRunStatus.running,
      startedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      variablesJson: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
      definitionJson: def.toJson(),
    );
    await h.repository.insert(run);
    final context = WorkflowContext(
      data: {
        'stories': [
          {'id': 'S01'},
        ],
      },
      variables: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
    );

    var taskCount = 0;
    String? storyTaskId;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      taskCount++;
      await Future<void>.delayed(Duration.zero);
      storyTaskId = e.taskId;
      await _bindWorktree(h, e.taskId, h.tempDir.path);
      await h.completeTask(e.taskId);
    });

    final executor = h.makeExecutor(
      turnAdapter: standardTurnAdapter(
        turnId: 'turn-cleanup',
        integrationBranch: 'dartclaw/integration',
        promoteWorkflowBranch: ({
          required runId,
          required projectId,
          required branch,
          required integrationBranch,
          required strategy,
          String? storyId,
        }) async => const WorkflowGitPromotionConflict(conflictingFiles: ['lib/foo.dart'], details: 'conflict'),
        captureWorkflowBranchSha: ({required projectId, required branch}) async => 'sha-cleanup',
        captureAndCleanWorktreeForRetry: ({required projectId, required branch, preAttemptSha}) async =>
            (sha: 'sha-cleanup', isDirty: true, cleanupError: 'cleanup failed: git reset --hard exit=1'),
      ),
    );

    await executor.execute(run, def, context);
    await sub.cancel();

    // Only 1 story task (no merge-resolve skill task — cleanup failed before invocation).
    expect(taskCount, equals(1));
    final finalRun = await h.repository.getById(run.id);
    expect(finalRun?.status, equals(WorkflowRunStatus.failed));

    final artifacts = storyTaskId != null ? await h.taskRepository.listArtifactsByTask(storyTaskId!) : <TaskArtifact>[];
    final mrArtifacts = artifacts.where((a) => a.name.startsWith('merge_resolve_iter_'));
    expect(mrArtifacts, isNotEmpty, reason: 'synthetic artifact must be written on cleanup failure');

    final artifactFile = File(mrArtifacts.first.path);
    final decoded = jsonDecode(await artifactFile.readAsString()) as Map<String, dynamic>;
    final artifact = MergeResolveAttemptArtifact.fromJson(decoded);
    expect(artifact.outcome, equals('failed'));
    expect(artifact.errorMessage, contains('cleanup failed'));
  });

  // ---------------------------------------------------------------------------
  // Artifact filename scoping — iterIndex in name (CRITICAL 3)
  // ---------------------------------------------------------------------------

  test('artifact filename includes iter-index to avoid collisions across stories', () async {
    final def = _mergeResolveDef(maxAttempts: 1);
    final run = WorkflowRun(
      id: 'run-filename',
      definitionName: def.name,
      status: WorkflowRunStatus.running,
      startedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      variablesJson: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
      definitionJson: def.toJson(),
    );
    await h.repository.insert(run);
    final context = WorkflowContext(
      data: {
        'stories': [
          {'id': 'S01'},
          {'id': 'S02'},
        ],
      },
      variables: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
    );

    int promoteCallCount = 0;
    final allStoryTaskIds = <String>[];
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      final task = await h.taskService.get(e.taskId);
      if (task != null && task.configJson.containsKey('_workflowMergeResolveEnv')) {
        await h.completeTaskWithOutcome(e.taskId, outputs: _mergeResolveOutputs(outcome: 'resolved'));
        return;
      }
      allStoryTaskIds.add(e.taskId);
      await _bindWorktree(h, e.taskId, h.tempDir.path);
      await h.completeTask(e.taskId);
    });

    final executor = h.makeExecutor(
      turnAdapter: standardTurnAdapter(
        turnId: 'turn-fn',
        integrationBranch: 'dartclaw/integration',
        promoteWorkflowBranch:
            ({
              required runId,
              required projectId,
              required branch,
              required integrationBranch,
              required strategy,
              String? storyId,
            }) async {
              promoteCallCount++;
              // Return conflict on first promotion call per story (odd calls), success on even.
              if (promoteCallCount.isOdd) {
                return const WorkflowGitPromotionConflict(conflictingFiles: ['lib/foo.dart'], details: 'conflict');
              }
              return const WorkflowGitPromotionSuccess(commitSha: 'abc');
            },
        captureWorkflowBranchSha: ({required projectId, required branch}) async => 'sha-fn',
        captureAndCleanWorktreeForRetry: ({required projectId, required branch, preAttemptSha}) async =>
            (sha: 'sha-fn', isDirty: false, cleanupError: null),
      ),
    );

    await executor.execute(run, def, context);
    await sub.cancel();

    // Collect all merge-resolve artifacts across story tasks.
    final allArtifacts = <TaskArtifact>[];
    for (final tid in allStoryTaskIds) {
      allArtifacts.addAll(await h.taskRepository.listArtifactsByTask(tid));
    }
    final mrArtifacts = allArtifacts.where((a) => a.name.startsWith('merge_resolve_iter_')).toList();
    expect(mrArtifacts.isNotEmpty, isTrue);

    // All artifact names must be unique (no collision across different iterIndex values).
    final names = mrArtifacts.map((a) => a.name).toList();
    expect(names.toSet().length, equals(names.length), reason: 'no duplicate artifact names');

    // Each artifact name must embed the iter index.
    for (final name in names) {
      expect(name, matches(RegExp(r'merge_resolve_iter_\d+_attempt_\d+\.json')));
    }
  });

  // ---------------------------------------------------------------------------
  // C1 (2026-04-26 gap reviews): merge-resolve task is bound to the conflicted
  // iteration, not a workflow-shared worktree. The synthetic step's spawn must
  // propagate `mapCtx` so the dispatcher tags the task with `_mapIterationIndex`
  // and the worktree binder routes it to `runId:map:<iterIndex>`. Without this,
  // the skill executes against integration HEAD instead of the story branch.
  // ---------------------------------------------------------------------------

  test('C1 — merge-resolve task carries _mapIterationIndex matching the conflicted iteration', () async {
    final def = _mergeResolveDef();
    final run = WorkflowRun(
      id: 'run-c1',
      definitionName: def.name,
      status: WorkflowRunStatus.running,
      startedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      variablesJson: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
      definitionJson: def.toJson(),
    );
    await h.repository.insert(run);
    final context = WorkflowContext(
      data: {
        'stories': [
          {'id': 'S01'},
        ],
      },
      variables: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
    );

    String? storyTaskId;
    String? mergeResolveTaskId;
    int? mergeResolveMapIterationIndex;
    int? mergeResolveMapIterationTotal;
    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      final task = await h.taskService.get(e.taskId);
      if (task != null && task.configJson.containsKey('_workflowMergeResolveEnv')) {
        mergeResolveTaskId = e.taskId;
        mergeResolveMapIterationIndex = task.workflowStepExecution?.mapIterationIndex;
        mergeResolveMapIterationTotal = task.workflowStepExecution?.mapIterationTotal;
        await h.completeTaskWithOutcome(e.taskId, outputs: _mergeResolveOutputs(outcome: 'resolved'));
        return;
      }
      storyTaskId = e.taskId;
      await _bindWorktree(h, e.taskId, h.tempDir.path);
      await h.completeTask(e.taskId);
    });

    bool firstPromotion = true;
    final executor = h.makeExecutor(
      turnAdapter: standardTurnAdapter(
        turnId: 'turn-c1',
        integrationBranch: 'dartclaw/integration',
        promoteWorkflowBranch:
            ({
              required runId,
              required projectId,
              required branch,
              required integrationBranch,
              required strategy,
              String? storyId,
            }) async {
              if (firstPromotion) {
                firstPromotion = false;
                return const WorkflowGitPromotionConflict(conflictingFiles: ['lib/foo.dart'], details: 'conflict');
              }
              return const WorkflowGitPromotionSuccess(commitSha: 'abc123');
            },
        captureWorkflowBranchSha: ({required projectId, required branch}) async => 'sha-c1',
        captureAndCleanWorktreeForRetry: ({required projectId, required branch, preAttemptSha}) async =>
            (sha: 'sha-c1', isDirty: false, cleanupError: null),
      ),
    );

    await executor.execute(run, def, context);
    await sub.cancel();

    expect(storyTaskId, isNotNull, reason: 'story task should have been dispatched');
    expect(mergeResolveTaskId, isNotNull, reason: 'merge-resolve task should have been dispatched');
    expect(
      mergeResolveMapIterationIndex,
      equals(0),
      reason:
          'C1: merge-resolve synthetic step must propagate the conflicted iteration\'s '
          'MapContext so the WorkflowStepExecution carries mapIterationIndex; without this '
          'the worktree binder routes the task away from the story-branch worktree '
          '(per workflow_worktree_binder.dart workflowOwnedWorktreeKey logic).',
    );
    expect(
      mergeResolveMapIterationTotal,
      equals(1),
      reason: 'C1: mapIterationTotal must also be propagated for downstream consumers.',
    );
  });

  // ---------------------------------------------------------------------------
  // H1 (2026-04-26 gap reviews): the merge-resolve attempt must run under
  // _workflowGitRepoLock so a concurrent sibling promotion cannot mutate the
  // integration branch mid-resolution. Verifies the wiring: when the host
  // provides `runResolverAttemptUnderLock`, plumbing routes each attempt body
  // through it (env-injection → skill → promote retry).
  // ---------------------------------------------------------------------------

  test('H1 — resolver attempt runs through runResolverAttemptUnderLock callback', () async {
    final def = _mergeResolveDef();
    final run = WorkflowRun(
      id: 'run-h1',
      definitionName: def.name,
      status: WorkflowRunStatus.running,
      startedAt: DateTime.now(),
      updatedAt: DateTime.now(),
      variablesJson: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
      definitionJson: def.toJson(),
    );
    await h.repository.insert(run);
    final context = WorkflowContext(
      data: {
        'stories': [
          {'id': 'S01'},
        ],
      },
      variables: const {'PROJECT': 'proj1', 'BRANCH': 'main'},
    );

    var lockEnterCount = 0;
    var lockExitCount = 0;
    var initialPromotionConflictWhileLockHeld = false;
    var skillTaskDispatchedWhileLockHeld = false;

    final sub = h.eventBus.on<TaskStatusChangedEvent>().where((e) => e.newStatus == TaskStatus.queued).listen((
      e,
    ) async {
      await Future<void>.delayed(Duration.zero);
      final task = await h.taskService.get(e.taskId);
      if (task != null && task.configJson.containsKey('_workflowMergeResolveEnv')) {
        // Skill task dispatch — assert lock is held at this moment.
        if (lockEnterCount > lockExitCount) {
          skillTaskDispatchedWhileLockHeld = true;
        }
        await h.completeTaskWithOutcome(e.taskId, outputs: _mergeResolveOutputs(outcome: 'resolved'));
        return;
      }
      await _bindWorktree(h, e.taskId, h.tempDir.path);
      await h.completeTask(e.taskId);
    });

    bool firstPromotion = true;
    final executor = h.makeExecutor(
      turnAdapter: standardTurnAdapter(
        turnId: 'turn-h1',
        integrationBranch: 'dartclaw/integration',
        promoteWorkflowBranch:
            ({
              required runId,
              required projectId,
              required branch,
              required integrationBranch,
              required strategy,
              String? storyId,
            }) async {
              if (firstPromotion) {
                firstPromotion = false;
                initialPromotionConflictWhileLockHeld = lockEnterCount > lockExitCount;
                return const WorkflowGitPromotionConflict(conflictingFiles: ['lib/foo.dart'], details: 'conflict');
              }
              return const WorkflowGitPromotionSuccess(commitSha: 'h1-ok');
            },
        captureWorkflowBranchSha: ({required projectId, required branch}) async => 'sha-h1',
        captureAndCleanWorktreeForRetry: ({required projectId, required branch, preAttemptSha}) async =>
            (sha: 'sha-h1', isDirty: false, cleanupError: null),
        runResolverAttemptUnderLock: <T>({required projectId, required body}) async {
          lockEnterCount++;
          try {
            return await body();
          } finally {
            lockExitCount++;
          }
        },
      ),
    );

    await executor.execute(run, def, context);
    await sub.cancel();

    expect(
      lockEnterCount,
      greaterThanOrEqualTo(1),
      reason: 'H1: each merge-resolve attempt body must run under runResolverAttemptUnderLock',
    );
    expect(lockEnterCount, equals(lockExitCount), reason: 'H1: lock must always be released');
    expect(
      initialPromotionConflictWhileLockHeld,
      isTrue,
      reason: 'H1: initial promote and resolver retries must share the same lock span',
    );
    expect(
      skillTaskDispatchedWhileLockHeld,
      isTrue,
      reason: 'H1: skill task dispatch must occur inside the locked attempt body',
    );

    final finalRun = await h.repository.getById(run.id);
    expect(finalRun?.status, equals(WorkflowRunStatus.completed));
  });

  // ---------------------------------------------------------------------------
  // Outcome output contract (ADR-054) — the declared enum is the only answer
  // the host accepts; it never invents one.
  // ---------------------------------------------------------------------------

  group('merge_resolve.outcome contract', () {
    test('absent outcome is reported as a contract failure naming the key', () async {
      final artifact = await _runSingleAttempt(
        h,
        runId: 'run-outcome-absent',
        outputs: _mergeResolveOutputs(outcome: null),
      );

      expect(
        artifact.errorMessage,
        allOf(contains('merge_resolve.outcome'), contains('absent')),
        reason: 'a skill that never declared an outcome must be reported as such, not defaulted to failure',
      );
      expect(artifact.errorMessage, isNot(equals('failed')));
    });

    test('out-of-vocabulary outcome is reported as a contract failure naming the offending value', () async {
      final artifact = await _runSingleAttempt(
        h,
        runId: 'run-outcome-invalid',
        outputs: _mergeResolveOutputs(outcome: 'done'),
      );

      expect(
        artifact.outcome,
        equals('failed'),
        reason: 'a value outside the declared enum is never carried into the audit record',
      );
      expect(artifact.errorMessage, allOf(contains('merge_resolve.outcome'), contains('done')));
    });

    for (final declared in const ['resolved', 'failed', 'cancelled']) {
      test("declared outcome '$declared' is recorded verbatim", () async {
        final artifact = await _runSingleAttempt(
          h,
          runId: 'run-outcome-$declared',
          outputs: _mergeResolveOutputs(outcome: declared, errorMessage: 'agent said $declared'),
        );

        expect(artifact.outcome, equals(declared));
        expect(
          artifact.errorMessage ?? '',
          isNot(contains('merge_resolve.outcome')),
          reason: 'a value inside the declared enum is not a contract failure',
        );
      });
    }

    test('absent error message on a failed outcome stays absent', () async {
      final artifact = await _runSingleAttempt(
        h,
        runId: 'run-error-absent',
        outputs: _mergeResolveOutputs(outcome: 'failed'),
      );

      expect(artifact.outcome, equals('failed'));
      expect(
        artifact.errorMessage,
        isNull,
        reason: "an unstated error message is absent, not the literal string 'failed'",
      );
    });

    test('stated error message is recorded verbatim', () async {
      final artifact = await _runSingleAttempt(
        h,
        runId: 'run-error-stated',
        outputs: _mergeResolveOutputs(outcome: 'failed', errorMessage: 'token_ceiling exceeded at test'),
      );

      expect(artifact.errorMessage, equals('token_ceiling exceeded at test'));
    });

    test('stated null error message stays null', () async {
      final artifact = await _runSingleAttempt(
        h,
        runId: 'run-error-null',
        outputs: {
          ..._mergeResolveOutputs(outcome: 'failed'),
          'merge_resolve.error_message': null,
        },
      );

      expect(artifact.outcome, equals('failed'));
      expect(
        artifact.errorMessage,
        isNull,
        reason: 'the declared schema allows null; the host records absence, never a stringified sentinel',
      );
    });

    test('non-string error message is reported as a contract failure naming the key', () async {
      final artifact = await _runSingleAttempt(
        h,
        runId: 'run-error-nonstring',
        outputs: {
          ..._mergeResolveOutputs(outcome: 'failed'),
          'merge_resolve.error_message': 42,
        },
      );

      expect(
        artifact.errorMessage,
        allOf(contains('merge_resolve.error_message'), contains('42')),
        reason: 'a value outside the declared string-or-null schema is reported, never coerced',
      );
    });

    test('conflicted files are the ones promotion reported, not a skill claim', () async {
      final artifact = await _runSingleAttempt(
        h,
        runId: 'run-conflicted-files',
        outputs: {
          ..._mergeResolveOutputs(),
          'merge_resolve.conflicted_files': const ['lib/skill_claimed.dart'],
        },
      );

      expect(
        artifact.conflictedFiles,
        equals(const ['lib/foo.dart']),
        reason: 'the conflicted set has one authority — the promotion result — and the skill declares no such output',
      );
    });
  });
}
