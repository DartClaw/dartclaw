import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'host_worktree_git.dart';

import 'package:uuid/uuid.dart';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart'
    show
        systemReviewResolver,
        DatabaseAgentExecutionRepository,
        DatabaseExecutionRepositoryTransactor,
        DatabaseTaskRepository,
        PostgresBackend,
        TaskEventService,
        ReviewResolver,
        ReviewResolverKind,
        ArtifactKind,
        EventBus,
        ReviewFeedback,
        ReviewFeedbackRepository,
        ReviewFeedbackResolution,
        RunOrigin,
        Task,
        TaskArtifact,
        TaskRepository,
        TaskReviewReadyEvent,
        TaskStatus,
        TaskStatusChangedEvent,
        WorkflowTaskService;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowRunRepository, WorkflowEffects, DatabaseWorkflowRunRepository;

import 'delegated_turn_provenance.dart';
import 'task_config_view.dart';
import 'task_event_recorder.dart';

part 'task_effects.dart';

/// Thrown when a task transition fails because the stored version does not
/// match the expected version (concurrent modification detected).
class VersionConflictException implements Exception {
  final String taskId;
  final int expectedVersion;
  final int currentVersion;

  const new({required this.taskId, required this.expectedVersion, required this.currentVersion});

  @override
  String toString() =>
      'VersionConflictException: task $taskId was modified concurrently '
      '(expected version $expectedVersion, found $currentVersion)';
}

final class WorkAdmissionRefused extends StateError {
  new(super.message);
}

/// Business logic layer for task CRUD and lifecycle operations.
class TaskService implements WorkflowTaskService {
  final TaskRepository _repo;
  final TaskEffects? effects;
  bool _recovering = false;
  final AgentExecutionRepository? _agentExecutionRepository;
  final ExecutionRepositoryTransactor? _executionTransactor;
  final EventBus? _eventBus;
  final TaskEventRecorder? _eventRecorder;
  final ReviewFeedbackRepository? _reviewFeedback;
  final WorkflowRunRepository? _workflowRuns;
  final String? Function(RunOrigin origin)? _workRefusal;
  // A restart interrupts running work. A persisted comment alone must never reauthorize dispatch.
  final _pendingRevisions = <String>{};

  /// [eventRecorder] and [reviewFeedback] require [executionTransactor] over the same store as the task.
  /// Standalone records the timeline and omits the hosted review feedback row.
  new(
    this._repo, {
    this.effects,
    AgentExecutionRepository? agentExecutionRepository,
    ExecutionRepositoryTransactor? executionTransactor,
    EventBus? eventBus,
    TaskEventRecorder? eventRecorder,
    ReviewFeedbackRepository? reviewFeedback,
    WorkflowRunRepository? workflowRuns,
    String? Function(RunOrigin origin)? workRefusal,
  }) : _agentExecutionRepository = agentExecutionRepository,
       _executionTransactor = executionTransactor,
       _eventBus = eventBus,
       _eventRecorder = eventRecorder,
       _reviewFeedback = reviewFeedback,
       _workflowRuns = workflowRuns,
       _workRefusal = workRefusal {
    if ((reviewFeedback != null || eventRecorder != null) && executionTransactor == null) {
      throw ArgumentError('Task events and review feedback require an execution transactor', 'executionTransactor');
    }
  }

  /// Rechecks the recorded authority before taking any execution action.
  Future<void> requireExecutionAuthority(Task task) =>
      _requireResolvedWorkOrigin(() => delegatedWorkOrigin(task, _workflowRuns));

  Future<void> _requireResolvedWorkOrigin(FutureOr<RunOrigin> Function() resolve) async {
    if (_workRefusal == null) return;
    final RunOrigin origin;
    try {
      origin = await resolve();
    } on FormatException catch (error) {
      throw WorkAdmissionRefused('Work origin is unverified. ${error.message}');
    } on StateError catch (error) {
      throw WorkAdmissionRefused(error.message);
    }
    _requireWorkOrigin(origin);
  }

  void _requireWorkOrigin(RunOrigin origin) {
    if (_workRefusal?.call(origin) case final refusal?) throw WorkAdmissionRefused(refusal);
  }

  /// Creates a new task.
  ///
  /// When [autoStart] is true the task is queued immediately and a
  /// [TaskStatusChangedEvent] is fired for the draft→queued transition. The
  /// stored origin is [origin] alone, whatever `configJson` carries.
  @override
  Future<Task> create({
    required String id,
    required String title,
    required String description,
    bool autoStart = false,
    String? acceptanceCriteria,
    String? createdBy,
    String? provider,
    String? model,
    String? sessionId,
    String? agentExecutionId,
    String? projectId,
    int? maxTokens,
    String? workflowRunId,
    String? securityProfile,
    int? stepIndex,
    int maxRetries = 0,
    Map<String, dynamic> configJson = const {},
    DateTime? now,
    String trigger = 'system',
    RunOrigin origin = RunOrigin.unknown,
  }) async {
    final runId = _trimmedOrNull(workflowRunId);
    if (runId == null) {
      _requireWorkOrigin(origin);
    } else {
      await _requireResolvedWorkOrigin(() => workflowWorkOrigin(runId, _workflowRuns));
    }
    if (configJson.containsKey(TaskConfigView.securityProfileKey)) {
      throw ArgumentError.value(
        configJson[TaskConfigView.securityProfileKey],
        'configJson',
        '${TaskConfigView.securityProfileKey} is host-reserved; declare it through the authenticated task API',
      );
    }
    final normalizedSecurityProfile = _trimmedOrNull(securityProfile);
    if (normalizedSecurityProfile != null && !containerSecurityProfiles.contains(normalizedSecurityProfile)) {
      throw ArgumentError.value(
        securityProfile,
        'securityProfile',
        'must be one of: ${containerSecurityProfiles.join(', ')}',
      );
    }
    final timestamp = now ?? DateTime.now();
    final configuredProvider = provider ?? configJson['provider'] as String?;
    if (configuredProvider != null && configuredProvider.trim().isEmpty) {
      throw ArgumentError.value(configuredProvider, 'provider', 'must not be blank');
    }
    final rawProvider = _trimmedOrNull(configuredProvider);
    final persistedProvider = rawProvider == null ? null : ProviderIdentity.normalize(rawProvider);
    final persistedModel = _trimmedOrNull(model) ?? _trimmedOrNull(configJson['model'] as String?);
    final persistedSessionId = _trimmedOrNull(sessionId);
    final normalizedMaxTokens = maxTokens != null && maxTokens > 0 ? maxTokens : null;
    final sanitizedConfig = Map<String, dynamic>.from(configJson)
      ..remove('model')
      ..remove('origin');
    if (origin.surface != RunOrigin.unknown.surface) sanitizedConfig['origin'] = origin.toJson();
    if (normalizedSecurityProfile != null) {
      sanitizedConfig[TaskConfigView.securityProfileKey] = normalizedSecurityProfile;
    }
    final persistedAgentExecutionId = agentExecutionId?.trim().isEmpty ?? true ? null : agentExecutionId?.trim();
    final agentExecutionRepository = _agentExecutionRepository;
    final createdExecution =
        (persistedAgentExecutionId == null || await _shouldCreateAgentExecution(persistedAgentExecutionId))
        ? AgentExecution(
            id: persistedAgentExecutionId ?? 'ae-$id',
            provider: persistedProvider,
            model: persistedModel,
            sessionId: persistedSessionId,
            budgetTokens: normalizedMaxTokens,
          )
        : null;
    final linkedExecution =
        createdExecution == null && persistedAgentExecutionId != null && agentExecutionRepository != null
        ? await agentExecutionRepository.get(persistedAgentExecutionId)
        : null;
    final effectiveExecution = createdExecution ?? linkedExecution;
    var task = Task(
      id: id,
      title: title,
      description: description,
      acceptanceCriteria: acceptanceCriteria,
      configJson: sanitizedConfig,
      createdAt: timestamp,
      createdBy: createdBy,
      provider: effectiveExecution == null ? persistedProvider : null,
      model: effectiveExecution == null ? persistedModel : null,
      agentExecutionId: persistedAgentExecutionId ?? effectiveExecution?.id,
      agentExecution: effectiveExecution,
      projectId: projectId?.trim().isEmpty ?? true ? null : projectId?.trim(),
      maxTokens: effectiveExecution == null ? normalizedMaxTokens : null,
      workflowRunId: runId,
      stepIndex: stepIndex,
      maxRetries: maxRetries > 0 ? maxRetries : 0,
    );
    if (autoStart) {
      task = task.transition(TaskStatus.queued, now: timestamp);
    }
    await _commit(() async {
      if (createdExecution != null) await agentExecutionRepository?.create(createdExecution);
      await _repo.insert(task);
      if (autoStart) {
        await _eventRecorder?.recordStatusChanged(
          task.id,
          oldStatus: TaskStatus.draft,
          newStatus: task.status,
          trigger: trigger,
        );
      }
    });
    if (autoStart) {
      _fireEvent(
        TaskStatusChangedEvent(
          taskId: task.id,
          oldStatus: TaskStatus.draft,
          newStatus: task.status,
          trigger: trigger,
          timestamp: timestamp,
        ),
      );
    }
    return task;
  }

  /// Returns the task with [id], or null when missing.
  @override
  Future<Task?> get(String id) => _repo.getById(id);

  /// Run-list fields only on the hosted store.
  Future<List<Task>> summaries({TaskStatus? status}) => switch (_repo) {
    final DatabaseTaskRepository db when effects != null => db.summaries(status: status),
    _ => list(status: status),
  };

  /// Lists tasks with an optional status filter.
  @override
  Future<List<Task>> list({TaskStatus? status}) => _repo.list(status: status);

  /// Non-chat revisions committed in this process and still waiting for a worker.
  Future<List<Task>> pendingRevisions() async {
    final pending = await Future.wait(_pendingRevisions.map(get));
    return pending.whereType<Task>().where((task) => task.status == TaskStatus.running).toList();
  }

  /// Consumes the revision once, after admission and before execution.
  Future<bool> claimRevision(Task task) async {
    final current = await get(task.id);
    return current?.status == TaskStatus.running &&
        current?.version == task.version &&
        _pendingRevisions.remove(task.id);
  }

  /// Resolves execution authority through the persisted parent for workflow-owned work.
  Future<RunOrigin> workOrigin(Task task) => delegatedWorkOrigin(task, _workflowRuns);

  /// Lists tasks whose `workflowRunId` is in [runIds].
  @override
  Future<List<Task>> listByWorkflowRunIds(Iterable<String> runIds) => _repo.listByWorkflowRunIds(runIds);

  /// Applies a lifecycle transition, optionally requiring the caller’s [expectedVersion].
  ///
  /// Fires [TaskStatusChangedEvent] (and [TaskReviewReadyEvent] when entering
  /// review) after a successful repository write.
  ///
  /// A [feedback] row commits in the same transaction as the status change, so neither commits without the other;
  /// it is dropped when the service has no feedback store.
  ///
  /// Throws [VersionConflictException] when the row was modified concurrently
  /// (version mismatch). Throws [StateError] when the status changed
  /// concurrently. Throws [ArgumentError] when the task does not exist.
  @override
  Future<Task> transition(
    String taskId,
    TaskStatus newStatus, {
    DateTime? now,
    Map<String, dynamic>? configJson,
    String trigger = 'system',
    ReviewFeedback? feedback,
    int? expectedVersion,
  }) async {
    final task = await _requireTask(taskId, expectedVersion: expectedVersion);
    if (newStatus == TaskStatus.queued || newStatus == TaskStatus.running) await requireExecutionAuthority(task);
    final oldStatus = task.status;
    if (!_recovering) {
      await effects?.requireClear(
        task.id,
        accepting: newStatus == TaskStatus.accepted || oldStatus == TaskStatus.running,
      );
    }
    final timestamp = now ?? DateTime.now();
    final source = configJson == null ? task : task.copyWith(configJson: configJson);
    // A verified late receipt can complete the original interrupted execution without a second checkout.
    final active = _recovering && oldStatus == TaskStatus.interrupted
        ? source.copyWith(status: TaskStatus.running)
        : source;
    final transitioned = active.transition(newStatus, now: timestamp);
    final nextExecution = _nextAgentExecutionForTransition(task, transitioned);
    final persistedTransition = transitioned.copyWith(agentExecution: nextExecution);
    final updated = await _persistTransition(
      original: task,
      transitioned: persistedTransition,
      nextExecution: nextExecution,
      trigger: trigger,
      timestamp: timestamp,
      feedback: feedback,
    );
    if (!updated) {
      final current = await _repo.getById(taskId);
      if (current == null) {
        throw ArgumentError('Task not found: $taskId');
      }
      if (current.version != task.version) {
        throw VersionConflictException(taskId: taskId, expectedVersion: task.version, currentVersion: current.version);
      }
      throw StateError('Task status changed concurrently: expected ${task.status.name}, found ${current.status.name}');
    }
    if (newStatus == TaskStatus.running &&
        feedback?.resolution == ReviewFeedbackResolution.pushBack &&
        task.deliveryOrigin.chat == null) {
      _pendingRevisions.add(taskId);
    } else {
      _pendingRevisions.remove(taskId);
    }
    _fireEvent(
      TaskStatusChangedEvent(
        taskId: taskId,
        oldStatus: oldStatus,
        newStatus: newStatus,
        trigger: trigger,
        timestamp: timestamp,
      ),
    );
    if (newStatus == TaskStatus.review) {
      _fireReviewReadyEvent(taskId);
    }
    return persistedTransition.copyWith(version: task.version + 1);
  }

  static const _sentinel = Object();

  /// Persist the revision before handing its reply to the channel.
  Future<Task> finishRevision(Task task, TaskStatus status) => transition(
    task.id,
    status,
    expectedVersion: task.version,
    configJson: {...task.configJson}..remove('pushBackComment'),
  );

  /// Updates mutable fields on a non-terminal task. Supply [expectedVersion]
  /// when the change depends on an earlier read of the task.
  ///
  /// Passing null for [sessionId] clears the session ID on retry.
  /// Use [retryCount] to update the retry attempt counter.
  /// Omitting [containerJson] retains placement; passing `null` clears it.
  Future<Task> updateFields(
    String taskId, {
    String? title,
    String? description,
    String? acceptanceCriteria,
    Map<String, dynamic>? configJson,
    Object? sessionId = _sentinel,
    Object? containerJson = _sentinel,
    Map<String, dynamic>? worktreeJson,
    String? projectId,
    int? retryCount,
    int? expectedVersion,
  }) async {
    final task = await _requireTask(taskId, expectedVersion: expectedVersion);
    await effects?.requireClear(task.id);
    if (task.status.terminal) {
      throw StateError('Cannot update terminal task: ${task.status.name}');
    }

    final resolvedSessionId = identical(sessionId, _sentinel) ? task.sessionId : sessionId as String?;
    final currentExecution = task.agentExecution;
    final resolvedContainerJson = identical(containerJson, _sentinel)
        ? currentExecution?.containerJson
        : containerJson as String?;
    final fallbackExecutionId = task.agentExecutionId ?? 'legacy-ae:${task.id}';
    final nextExecution = identical(sessionId, _sentinel) && identical(containerJson, _sentinel)
        ? currentExecution
        : currentExecution?.copyWith(sessionId: resolvedSessionId, containerJson: resolvedContainerJson) ??
              (resolvedSessionId == null && resolvedContainerJson == null
                  ? null
                  : AgentExecution(
                      id: fallbackExecutionId,
                      sessionId: resolvedSessionId,
                      containerJson: resolvedContainerJson,
                    ));

    final updated = task.copyWith(
      title: title,
      description: description,
      acceptanceCriteria: acceptanceCriteria ?? task.acceptanceCriteria,
      configJson: configJson ?? task.configJson,
      worktreeJson: worktreeJson ?? task.worktreeJson,
      sessionId: resolvedSessionId,
      agentExecutionId: nextExecution?.id ?? task.agentExecutionId,
      agentExecution: nextExecution,
      projectId: projectId ?? task.projectId,
      retryCount: retryCount,
    );

    final agentExecutionRepository = _agentExecutionRepository;
    final bool persisted;
    if (nextExecution != currentExecution && nextExecution != null && agentExecutionRepository != null) {
      persisted = await _commit(() async {
        if (!await _repo.updateMutableFieldsIfStatus(updated, expectedStatus: task.status)) return false;
        await _persistAgentExecution(agentExecutionRepository, nextExecution);
        return true;
      });
    } else {
      persisted = await _repo.updateMutableFieldsIfStatus(updated, expectedStatus: task.status);
    }
    if (!persisted) {
      final current = await _repo.getById(taskId);
      if (current == null) {
        throw ArgumentError('Task not found: $taskId');
      }
      if (current.status.terminal) {
        throw StateError('Cannot update terminal task: ${current.status.name}');
      }
      if (current.version != task.version) {
        throw VersionConflictException(taskId: taskId, expectedVersion: task.version, currentVersion: current.version);
      }
      throw StateError('Task status changed concurrently: expected ${task.status.name}, found ${current.status.name}');
    }

    return updated.copyWith(version: task.version + 1);
  }

  /// Atomically merges [patch] into the task's `configJson` without touching
  /// any other mutable field.
  ///
  /// Use this for additive metadata writes (e.g. workflow token breakdown
  /// mirroring) where concurrent updates to disjoint config keys must not
  /// overwrite each other. The repository holds a row lock through the merge
  /// and write in one transaction.
  ///
  /// Returns the refreshed task, or the original if the task is missing or
  /// its status changed before the write. Terminal tasks are treated as a
  /// status drift: the merge is skipped and the refreshed task is returned,
  /// so late arrivals after a concurrent cancel/fail do not raise.
  Future<Task> mergeConfigJson(String taskId, Map<String, dynamic> patch) async {
    if (patch.isEmpty) {
      return await _repo.getById(taskId) ?? (throw ArgumentError('Task not found: $taskId'));
    }
    final task = await _requireTask(taskId);
    if (task.status.terminal) {
      return task;
    }
    await effects?.requireClear(taskId);
    await _repo.mergeConfigJsonIfStatus(taskId, patch, expectedStatus: task.status);
    // Return the freshest snapshot even when the merge was a no-op (e.g.
    // status drifted); callers downstream read-through this state.
    return await _repo.getById(taskId) ?? task;
  }

  /// Deletes a terminal task once its parent workflow can no longer resume.
  Future<void> delete(String taskId) async {
    final task = await _requireTask(taskId);
    if (!task.status.terminal) {
      throw StateError('Cannot delete non-terminal task: ${task.status.name}');
    }
    await requireArtifactRelease(task);
    if (effects case final owner?) {
      await owner._retire(task);
    } else {
      await _repo.delete(taskId);
    }
  }

  /// Deletion and age-based cleanup both preserve unproven external effects.
  Future<void> requireArtifactRelease(Task task) async {
    if (task.workflowRunId case final runId?) {
      if (effects case final owner?) await WorkflowEffects(owner._db).requireSettled(runId, recovering: true);
      final status = (await _workflowRuns?.getById(runId))?.status;
      if (status != WorkflowRunStatus.completed && status != WorkflowRunStatus.cancelled) {
        throw StateError('Cannot delete a workflow task until run $runId is completed or cancelled');
      }
    }
    await effects?.requireClear(task.id);
  }

  /// Adds an artifact row for a task.
  Future<TaskArtifact> addArtifact({
    required String id,
    required String taskId,
    required String name,
    required ArtifactKind kind,
    required String path,
    DateTime? now,
  }) async {
    if (await _repo.getById(taskId) == null) {
      throw StateError('Cannot add artifact for missing task: $taskId');
    }

    final artifact = TaskArtifact(
      id: id,
      taskId: taskId,
      name: name,
      kind: kind,
      path: path,
      createdAt: now ?? DateTime.now(),
    );
    await _repo.insertArtifact(artifact);
    return artifact;
  }

  /// Returns the artifact with [id], or null when missing.
  Future<TaskArtifact?> getArtifact(String id) async {
    final artifact = await _repo.getArtifactById(id);
    if (artifact != null) await effects?.verifyArtifacts(artifact.taskId, [artifact]);
    return artifact;
  }

  /// Lists artifacts for the task.
  @override
  Future<List<TaskArtifact>> listArtifacts(String taskId) async {
    final rows = await _repo.listArtifactsByTask(taskId);
    await effects?.verifyArtifacts(taskId, rows);
    return rows;
  }

  /// Deletes an artifact row.
  Future<void> deleteArtifact(String id) => _repo.deleteArtifact(id);

  /// Disposes the underlying repository.
  Future<void> dispose() => _repo.dispose();

  Future<Task> _requireTask(String taskId, {int? expectedVersion}) async {
    final task = await _repo.getById(taskId);
    if (task == null) {
      throw ArgumentError('Task not found: $taskId');
    }
    if (expectedVersion != null && task.version != expectedVersion) {
      throw VersionConflictException(taskId: taskId, expectedVersion: expectedVersion, currentVersion: task.version);
    }
    return task;
  }

  void _fireEvent(TaskStatusChangedEvent event) {
    _eventBus?.fireAfterCommit(event);
  }

  AgentExecution? _nextAgentExecutionForTransition(Task current, Task transitioned) {
    final execution = current.agentExecution;
    if (execution == null) {
      return current.agentExecution;
    }

    var nextExecution = execution;
    if (transitioned.startedAt != execution.startedAt && transitioned.startedAt != null) {
      nextExecution = nextExecution.copyWith(startedAt: transitioned.startedAt);
    }
    if (transitioned.completedAt != execution.completedAt) {
      nextExecution = nextExecution.copyWith(completedAt: transitioned.completedAt);
    }
    return nextExecution;
  }

  Future<bool> _persistTransition({
    required Task original,
    required Task transitioned,
    required AgentExecution? nextExecution,
    required String trigger,
    required DateTime timestamp,
    required ReviewFeedback? feedback,
  }) async {
    final execution = original.agentExecution;
    final repository = _agentExecutionRepository;
    final executionChanged =
        execution != null && repository != null && nextExecution != null && nextExecution != execution;
    final feedbackStore = feedback == null ? null : _reviewFeedback;
    if (effects == null && !executionChanged && feedbackStore == null && _eventRecorder == null) {
      return _repo.updateIfStatus(transitioned, expectedStatus: original.status);
    }
    return _commit(() async {
      if (!await _repo.updateIfStatus(transitioned, expectedStatus: original.status)) return false;
      if (original.status == TaskStatus.running || transitioned.status == TaskStatus.accepted || _recovering) {
        await effects?.settled(original.id);
      }
      if (executionChanged) {
        await _persistAgentExecution(repository, nextExecution);
      }
      if (feedback != null) await feedbackStore?.append(feedback);
      await _eventRecorder?.recordStatusChanged(
        original.id,
        oldStatus: original.status,
        newStatus: transitioned.status,
        trigger: trigger,
      );
      if (feedback?.resolution == ReviewFeedbackResolution.pushBack) {
        await _eventRecorder?.recordPushBack(original.id, comment: feedback!.text);
      }
      return true;
    });
  }

  Future<T> _commit<T>(Future<T> Function() write) {
    final transactor = _executionTransactor;
    if (transactor == null) return write();
    return EventBus.publishAfterCommit(() => transactor.transaction(write));
  }

  Future<void> _persistAgentExecution(AgentExecutionRepository repository, AgentExecution execution) async {
    final existing = await repository.get(execution.id);
    if (existing == null) {
      await repository.create(execution);
    } else if (existing != execution) {
      await repository.update(execution);
    }
  }

  String? _trimmedOrNull(String? value) {
    if (value == null) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  Future<bool> _shouldCreateAgentExecution(String? agentExecutionId) async {
    final repository = _agentExecutionRepository;
    if (agentExecutionId == null || repository == null) {
      return agentExecutionId == null;
    }
    return await repository.get(agentExecutionId) == null;
  }

  void _fireReviewReadyEvent(String taskId) {
    final eventBus = _eventBus;
    if (eventBus == null) return;
    // Fire asynchronously to avoid blocking transition(); artifact lookup is
    // best-effort — a missing or empty artifact list is still valid.
    _repo
        .listArtifactsByTask(taskId)
        .then((artifacts) {
          final artifactKinds = artifacts.map((a) => a.kind.name).toSet().toList()..sort();
          eventBus.fire(
            TaskReviewReadyEvent(
              taskId: taskId,
              artifactCount: artifacts.length,
              artifactKinds: artifactKinds,
              timestamp: DateTime.now(),
            ),
          );
        })
        .catchError((_) {
          // Best-effort: failure to list artifacts should not prevent the review ready notification.
        });
  }
}
