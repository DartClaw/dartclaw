part of 'workflow_service.dart';

extension _WorkflowRecovery on WorkflowService {
  void _requireWorkContinuation(WorkflowRun run, {bool approvalResolution = false}) {
    final refusal = _workRefusal?.call(run.origin);
    if (refusal == null) return;
    if (approvalResolution) throw WorkflowApprovalRefused(WorkflowApprovalRefusal.originRefused, refusal);
    throw StateError(refusal);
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
    await _rehydrateWorkflowWorktreeBinding(run);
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
