part of 'workflow_service.dart';

extension _WorkflowRecovery on WorkflowService {
  void _requireWorkContinuation(WorkflowRun run, {bool approvalResolution = false}) {
    final refusal = _workRefusal?.call(run.origin);
    if (refusal == null) return;
    if (approvalResolution) throw WorkflowApprovalRefused(WorkflowApprovalRefusal.originRefused, refusal);
    throw StateError(refusal);
  }

  Future<void> _rehydrateWorkflowWorktreeBinding(WorkflowRun run) async {
    final bindings = run.workflowWorktrees.isNotEmpty
        ? run.workflowWorktrees
        : await _repository.getWorktreeBindings(run.id);
    for (final binding in bindings) {
      if (binding.workflowRunId != run.id) {
        throw StateError(
          'Workflow worktree binding run ID mismatch: '
          'persisted ${binding.workflowRunId}, requested ${run.id}',
        );
      }
    }
    final hydrate = _gitContext?.hydrateBinding;
    if (_repository.ownsContext && bindings.isNotEmpty) {
      final id = workflowRunProjectId(run);
      final projects = _gitContext?.projectService;
      final project = id == null ? await projects?.defaultProject : await projects?.get(id);
      for (final binding in bindings) {
        final error = StateError(
          'Restore the matching workflow workspace ${binding.path} on ${binding.branch} for project $id',
        );
        if (project == null || !await Directory(binding.path).exists()) throw error;
        try {
          final branch = await _gitContext!.gitPort.currentBranch(binding.path, projectDir: project.localPath);
          if (branch != binding.branch) throw error;
        } on Exception {
          throw error;
        }
      }
    }
    if (hydrate == null) return;
    for (final binding in bindings) {
      await hydrate(binding);
    }
  }

  WorkflowExecutionCursor? _resumeCursor(WorkflowRun run, WorkflowDefinition definition) {
    final cursor = run.executionCursor;
    if (cursor != null) {
      return cursor;
    }

    final loopId = run.contextJson['_loop.current.id'] as String?;
    if (loopId == null) return null;
    final iteration = (run.contextJson['_loop.current.iteration'] as num?)?.toInt() ?? 1;
    final loopStepId = run.contextJson['_loop.current.stepId'] as String?;
    final loop = definition.loops.where((candidate) => candidate.id == loopId).firstOrNull;
    if (loop == null) return null;
    final fallbackStepId = loopStepId ?? loop.steps.first;
    final stepIndex = definition.steps.indexWhere((step) => step.id == fallbackStepId);
    if (stepIndex < 0) return null;
    return WorkflowExecutionCursor.loop(loopId: loopId, stepIndex: stepIndex, iteration: iteration, stepId: loopStepId);
  }

  void _logResumeCursor(WorkflowRun run, WorkflowExecutionCursor? cursor, {required String action}) {
    if (cursor == null) return;
    switch (cursor.nodeType) {
      case WorkflowExecutionCursorNodeType.loop:
        WorkflowService._log.info(
          "$action workflow '${run.definitionName}' (${run.id}): "
          "loop '${cursor.nodeId}' at iteration ${cursor.iteration ?? 1}"
          "${cursor.stepId != null ? ', step ${cursor.stepId}' : ''}",
        );
      case WorkflowExecutionCursorNodeType.foreach:
        WorkflowService._log.info(
          "$action workflow '${run.definitionName}' (${run.id}): "
          "foreach step '${cursor.nodeId}' with ${cursor.completedIndices.length}/"
          '${cursor.totalItems ?? cursor.resultSlots.length} completed iteration(s)',
        );
    }
  }

  String? _stepIdForRetry(WorkflowRun run, WorkflowDefinition definition, WorkflowExecutionCursor? executionCursor) {
    if (executionCursor?.stepId case final String stepId?) {
      return stepId;
    }
    if (run.contextJson['_parallel.failed.stepIds'] case final List<dynamic> failedIds when failedIds.isNotEmpty) {
      return failedIds.first as String;
    }
    final stepIndex = executionCursor?.stepIndex ?? run.currentStepIndex;
    if (stepIndex < 0 || stepIndex >= definition.steps.length) return null;
    return definition.steps[stepIndex].id;
  }

  Future<WorkflowContext?> _loadContext(String runId) async {
    final file = File(workflowRunContextJson(dataDir: _dataDir, runId: runId));
    if (!file.existsSync()) return null;
    try {
      final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      return WorkflowContext.fromJson(json);
    } catch (e) {
      WorkflowService._log.warning('Failed to load context for workflow $runId: $e');
      return null;
    }
  }

  Future<WorkflowContext> _loadResumeContext(WorkflowRun run, WorkflowExecutionCursor? executionCursor) async {
    if (_repository.ownsContext || executionCursor != null || run.contextJson['data'] is Map) {
      return WorkflowContext.fromJson(run.contextJson);
    }
    return await _loadContext(run.id) ?? WorkflowContext.fromJson(run.contextJson);
  }

  /// Retires the tasks a dead owner left unfinished, so the resumed cursor is the only thing dispatching work.
  Future<void> _retireUnfinishedTasks(String runId) async {
    for (final task in await _taskService.listByWorkflowRunIds([runId])) {
      final retired = switch (task.status) {
        TaskStatus.running => TaskStatus.interrupted,
        TaskStatus.queued => TaskStatus.cancelled,
        _ => null,
      };
      if (retired != null) await _taskService.transition(task.id, retired, trigger: 'workflow-takeover');
      // Includes the rows an earlier takeover interrupted.
      if ((retired ?? task.status) == TaskStatus.interrupted) _interruptedTaskIds.add(task.id);
    }
  }

  /// Recovers a single incomplete run from its persisted definition and context.
  Future<void> _recoverRun(WorkflowRun run) async {
    try {
      await _repository.effects?.requireSettled(run.id, recovering: true);
    } on StateError catch (error) {
      await _repository.update(
        run.copyWith(status: WorkflowRunStatus.paused, errorMessage: error.message, updatedAt: DateTime.now()),
        expectedStatus: run.status,
        expectedUpdatedAt: run.updatedAt,
      );
      return;
    }
    final workflowTasks = await _taskService.listByWorkflowRunIds([run.id]);
    // The restarted executor creates its own tasks and only observes their IDs.
    // Retire stale queue entries before any cursor can dispatch a replacement.
    for (final task in workflowTasks.where((task) => task.status == TaskStatus.queued)) {
      await _taskService.transition(task.id, TaskStatus.cancelled, trigger: 'workflow-recovery');
    }
    // A previous owner may already have dispatched this step. Even a cursor cannot prove it is safe to retry.
    if (workflowTasks.any((task) => task.status == TaskStatus.interrupted || task.status == TaskStatus.running)) {
      await pause(run.id);
      return;
    }
    if (_workRefusal?.call(run.origin) case final refusal?) {
      WorkflowService._log.warning('Refusing to recover workflow ${run.id}: $refusal');
      await _repository.update(
        run.copyWith(errorMessage: refusal),
        expectedStatus: run.status,
        expectedUpdatedAt: run.updatedAt,
      );
      return;
    }
    await _rehydrateWorkflowWorktreeBinding(run);
    // Load definition from snapshot.
    WorkflowDefinition definition;
    try {
      definition = WorkflowDefinition.fromJson(run.definitionJson);
    } catch (e) {
      WorkflowService._log.warning('Cannot recover workflow ${run.id}: failed to parse definition JSON: $e');
      return;
    }
    _ensureTaskPersistenceAvailable(_persistencePorts, definition);

    final executionCursor = _resumeCursor(run, definition);
    final context = await _loadResumeContext(run, executionCursor);
    if (executionCursor != null) {
      _logResumeCursor(run, executionCursor, action: 'Recovering');
      _cancelFlags.remove(run.id);
      _spawnExecutor(
        run,
        definition,
        context,
        startFromStepIndex: executionCursor.stepIndex,
        startCursor: executionCursor,
      );
      return;
    }

    final currentStep = definition.steps.elementAtOrNull(run.currentStepIndex);
    final heldPromotion = currentStep != null && context['${currentStep.id}.promotion'] == 'held';
    // A completed task may still be waiting for Git delivery or a revision
    // round. Recover at the workflow checkpoint in those cases.
    if (heldPromotion || run.contextJson.containsKey(workflowRevisionContextKey)) {
      WorkflowService._log.info(
        "Recovering workflow '${definition.name}' (${run.id}) from checkpoint at step ${run.currentStepIndex}",
      );
      _cancelFlags.remove(run.id);
      _spawnExecutor(run, definition, context, startFromStepIndex: run.currentStepIndex);
      return;
    }

    // Only the parent checkpoint settles outputs and error policy. A child
    // ending before that write cannot authorize skipping or repeating work.
    final seen = <int>{};
    for (final task in workflowTasks) {
      final index = task.stepIndex;
      if (index == null || index < run.currentStepIndex || !seen.add(index)) continue;
      if (task.status != TaskStatus.queued) {
        await pause(run.id);
        return;
      }
    }

    _cancelFlags.remove(run.id);
    _spawnExecutor(run, definition, context, startFromStepIndex: run.currentStepIndex);
  }
}
