import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart'
    show
        ArtifactKind,
        EventBus,
        ReviewFeedback,
        ReviewFeedbackRepository,
        RunOrigin,
        Task,
        TaskArtifact,
        TaskRepository,
        TaskReviewReadyEvent,
        TaskStatus,
        TaskStatusChangedEvent,
        WorkflowTaskService;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRunRepository;

import 'task_config_view.dart';
import 'task_event_recorder.dart';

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

/// Business logic layer for task CRUD and lifecycle operations.
class TaskService implements WorkflowTaskService {
  final TaskRepository _repo;
  final AgentExecutionRepository? _agentExecutionRepository;
  final ExecutionRepositoryTransactor? _executionTransactor;
  final EventBus? _eventBus;
  final TaskEventRecorder? _eventRecorder;
  final ReviewFeedbackRepository? _reviewFeedback;
  final WorkflowRunRepository? _workflowRuns;

  /// A [reviewFeedback] store needs [executionTransactor], because each row commits in its transition's transaction.
  /// Without one, as in the standalone file store, transitions handed a feedback row record nothing.
  new(
    this._repo, {
    AgentExecutionRepository? agentExecutionRepository,
    ExecutionRepositoryTransactor? executionTransactor,
    EventBus? eventBus,
    TaskEventRecorder? eventRecorder,
    ReviewFeedbackRepository? reviewFeedback,
    WorkflowRunRepository? workflowRuns,
  }) : _agentExecutionRepository = agentExecutionRepository,
       _executionTransactor = executionTransactor,
       _eventBus = eventBus,
       _eventRecorder = eventRecorder,
       _reviewFeedback = reviewFeedback,
       _workflowRuns = workflowRuns {
    if (reviewFeedback != null && executionTransactor == null) {
      throw ArgumentError('A review feedback store needs an execution transactor', 'reviewFeedback');
    }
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
    String? goalId,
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
      goalId: goalId,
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
      workflowRunId: workflowRunId?.trim().isEmpty ?? true ? null : workflowRunId?.trim(),
      stepIndex: stepIndex,
      maxRetries: maxRetries > 0 ? maxRetries : 0,
    );
    if (autoStart) {
      task = task.transition(TaskStatus.queued, now: timestamp);
    }
    final agentExecutions = agentExecutionRepository;
    final transactor = _executionTransactor;
    if (createdExecution != null && agentExecutions != null && transactor != null) {
      await transactor.transaction(() async {
        await agentExecutions.create(createdExecution);
        await _repo.insert(task);
      });
    } else if (createdExecution != null && agentExecutions != null) {
      await agentExecutions.create(createdExecution);
      await _repo.insert(task);
    } else {
      await _repo.insert(task);
    }
    if (autoStart) {
      await _eventRecorder?.recordStatusChanged(
        task.id,
        oldStatus: TaskStatus.draft,
        newStatus: task.status,
        trigger: trigger,
      );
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

  /// Lists tasks with an optional status filter.
  @override
  Future<List<Task>> list({TaskStatus? status}) => _repo.list(status: status);

  /// Lists tasks whose `workflowRunId` is in [runIds].
  @override
  Future<List<Task>> listByWorkflowRunIds(Iterable<String> runIds) => _repo.listByWorkflowRunIds(runIds);

  /// Applies a lifecycle transition.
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
  }) async {
    final task = await _requireTask(taskId);
    final oldStatus = task.status;
    final timestamp = now ?? DateTime.now();
    final transitioned = task.transition(newStatus, now: now);
    final nextExecution = _nextAgentExecutionForTransition(task, transitioned);
    final persistedTransition = task.copyWith(
      status: transitioned.status,
      configJson: configJson ?? transitioned.configJson,
      startedAt: transitioned.startedAt,
      completedAt: transitioned.completedAt,
      agentExecution: nextExecution,
    );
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
    await _eventRecorder?.recordStatusChanged(taskId, oldStatus: oldStatus, newStatus: newStatus, trigger: trigger);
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
    return persistedTransition;
  }

  static const _sentinel = Object();

  /// Updates mutable fields on a non-terminal task.
  ///
  /// Use [clearSessionId] to explicitly clear the session ID (e.g., on retry).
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
  }) async {
    final task = await _requireTask(taskId);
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

    final agentExecutionChanged = nextExecution != currentExecution;
    final agentExecutionRepository = _agentExecutionRepository;
    final transactor = _executionTransactor;
    bool persisted;
    if (agentExecutionChanged && nextExecution != null && agentExecutionRepository != null && transactor != null) {
      try {
        await transactor.transaction(() async {
          final mutableFieldsUpdated = await _repo.updateMutableFieldsIfStatus(updated, expectedStatus: task.status);
          if (!mutableFieldsUpdated) {
            throw const _TaskTransitionConflict();
          }
          await _persistAgentExecution(agentExecutionRepository, nextExecution, trigger: 'system');
        });
        persisted = true;
      } on _TaskTransitionConflict {
        persisted = false;
      }
    } else {
      persisted = await _repo.updateMutableFieldsIfStatus(updated, expectedStatus: task.status);
      if (persisted && agentExecutionChanged && nextExecution != null && agentExecutionRepository != null) {
        await _persistAgentExecution(agentExecutionRepository, nextExecution, trigger: 'system');
      }
    }
    if (!persisted) {
      final current = await _repo.getById(taskId);
      if (current == null) {
        throw ArgumentError('Task not found: $taskId');
      }
      if (current.status.terminal) {
        throw StateError('Cannot update terminal task: ${current.status.name}');
      }
      throw StateError('Task status changed concurrently: expected ${task.status.name}, found ${current.status.name}');
    }

    return updated;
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
    if (task.workflowRunId case final runId?) {
      final status = (await _workflowRuns?.getById(runId))?.status;
      if (status != WorkflowRunStatus.completed && status != WorkflowRunStatus.cancelled) {
        throw StateError('Cannot delete a workflow task until run $runId is completed or cancelled');
      }
    }
    await _repo.delete(taskId);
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
  Future<TaskArtifact?> getArtifact(String id) => _repo.getArtifactById(id);

  /// Lists artifacts for the task.
  @override
  Future<List<TaskArtifact>> listArtifacts(String taskId) => _repo.listArtifactsByTask(taskId);

  /// Deletes an artifact row.
  Future<void> deleteArtifact(String id) => _repo.deleteArtifact(id);

  /// Disposes the underlying repository.
  Future<void> dispose() => _repo.dispose();

  Future<Task> _requireTask(String taskId) async {
    final task = await _repo.getById(taskId);
    if (task == null) {
      throw ArgumentError('Task not found: $taskId');
    }
    return task;
  }

  void _fireEvent(TaskStatusChangedEvent event) {
    _eventBus?.fire(event);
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
    if (!executionChanged && feedbackStore == null) {
      return _repo.updateIfStatus(transitioned, expectedStatus: original.status);
    }

    final transactor = _executionTransactor;
    if (transactor != null) {
      try {
        await transactor.transaction(() async {
          final updated = await _repo.updateIfStatus(transitioned, expectedStatus: original.status);
          if (!updated) {
            throw const _TaskTransitionConflict();
          }
          if (executionChanged) {
            await _persistAgentExecution(repository, nextExecution, trigger: trigger, timestamp: timestamp);
          }
          await feedbackStore?.append(feedback!);
        });
        return true;
      } on _TaskTransitionConflict {
        return false;
      }
    }

    final updated = await _repo.updateIfStatus(transitioned, expectedStatus: original.status);
    if (!updated) {
      return false;
    }
    await _persistAgentExecution(repository!, nextExecution!, trigger: trigger, timestamp: timestamp);
    return true;
  }

  Future<void> _persistAgentExecution(
    AgentExecutionRepository repository,
    AgentExecution execution, {
    required String trigger,
    DateTime? timestamp,
  }) async {
    final existing = await repository.get(execution.id);
    if (existing == null) {
      await repository.create(execution);
    } else {
      await repository.update(execution, trigger: trigger, timestamp: timestamp);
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

final class _TaskTransitionConflict implements Exception {
  const new();
}
