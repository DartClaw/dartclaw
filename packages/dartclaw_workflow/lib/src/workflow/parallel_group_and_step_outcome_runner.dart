part of 'workflow_executor.dart';

const _parallelSettled = '_parallel.settled';

/// Runs parallel workflow groups and shared step-outcome merge helpers.
extension WorkflowExecutorParallelAndOutcomeRunner on WorkflowExecutor {
  Future<List<StepOutcome>> _executeParallelGroup(
    WorkflowRun run,
    WorkflowDefinition definition,
    List<WorkflowStep> group,
    WorkflowContext context,
    Map<String, StepOutcome> settled, {
    required String? activeWorkspaceRoot,
    bool Function()? isCancelled,
  }) async {
    if (isCancelled?.call() ?? false) return [];
    Future<StepOutcome> dispatch(WorkflowStep step) async {
      try {
        final stepIndex = definition.steps.indexOf(step);
        final result = await _executeStep(
          run,
          definition,
          step,
          context,
          activeWorkspaceRoot: activeWorkspaceRoot,
          stepIndex: stepIndex,
        );
        if (result == null) {
          return StepOutcome(
            step: step,
            outputs: const {},
            tokenCount: 0,
            success: false,
            error: 'step did not complete',
          );
        }
        return result;
      } catch (e, st) {
        WorkflowExecutor._log.severe("Parallel step '${step.name}' failed: $e", e, st);
        return StepOutcome(
          step: step,
          outputs: {},
          tokenCount: 0,
          success: false,
          executionError: true,
          error: e.toString(),
        );
      }
    }

    // Future.wait retains authored order. A sibling must never see another
    // member's outputs just because that member finished before a restart.
    return Future.wait(
      group.map((step) async {
        if (settled[step.id] case final saved?) return saved;
        final result = await dispatch(step);
        if (result.settlement != _StepSettlement.interrupted) await _checkpointParallelMember(run.id, result);
        return result;
      }),
    );
  }

  // The same saved receipts cover a mid-group restart and a retry after the join.
  Future<WorkflowRun> _recoverParallelUsage(WorkflowRun run) async {
    final saved = run.contextJson[_parallelSettled] as Map?;
    if (saved == null || !run.contextJson.containsKey('_accounting.baseComplete')) return run;
    final rows = Map<String, dynamic>.from(saved);
    var additional = 0;
    for (final id in rows.keys) {
      final row = rows[id] as Map;
      if (row['accountingReadError'] != true) continue;
      final task = await _taskService.get(row['taskId'] as String);
      if (task == null) return run;
      final usage = await _readStepTokenCount(task);
      if (!usage.complete) return run;
      additional += usage.knownTokens;
      final recovered = Map<String, dynamic>.from(row)
        ..remove('accountingReadError')
        ..remove('accountingStop')
        ..remove('accountingKnownBeforeReadError')
        ..['tokenCount'] = (row['accountingKnownBeforeReadError'] as int) + usage.knownTokens
        ..['tokenUsageComplete'] = true;
      if (row['accountingStop'] == true && row['outcome'] == 'succeeded') {
        recovered
          ..['success'] = true
          ..remove('error')
          ..remove('outcomeReason');
      }
      rows[id] = recovered;
    }
    // A recovered charge settles the spend, but an interrupted task still needs a fresh attempt.
    final complete = rows.values.every((row) => row['tokenUsageComplete'] == true);
    rows.removeWhere(
      (_, row) =>
          row['outcome'] == 'cancelled' ||
          (run.contextJson.containsKey('_parallel.failed.stepIds') && row['success'] != true),
    );
    final contextJson = Map.of(run.contextJson)..[_parallelSettled] = rows;
    final baseComplete = contextJson.remove('_accounting.baseComplete') as bool;
    final updated = run.copyWith(
      totalTokens: run.totalTokens + additional,
      tokenUsageComplete: baseComplete && complete,
      contextJson: contextJson,
      updatedAt: DateTime.now(),
    );
    await _repository.updateOwned(updated);
    return updated;
  }

  Future<Map<String, StepOutcome>> _restoreParallelMembers(WorkflowRun run, List<WorkflowStep> group) async {
    final saved = run.contextJson[_parallelSettled] as Map?;
    if (saved == null) return const {};
    final restored = <String, StepOutcome>{};
    for (final step in group) {
      if (!saved.containsKey(step.id)) continue;
      final row = saved[step.id] as Map;
      final taskId = row['taskId'] as String?;
      final task = taskId == null ? null : await _taskService.get(taskId);
      if (taskId != null && task == null) throw StateError('Missing settled parallel task $taskId');
      restored[step.id] = StepOutcome(
        step: step,
        task: task,
        outputs: (row['outputs'] as Map).cast<String, dynamic>(),
        tokenCount: row['tokenCount'] as int,
        tokenUsageComplete: row['tokenUsageComplete'] as bool,
        success: row['success'] as bool,
        outcome: row['outcome'] as String?,
        outcomeReason: row['outcomeReason'] as String?,
        error: row['error'] as String?,
        executionError: row['executionError'] == true,
        awaitingApproval: row['awaitingApproval'] == true,
        accountingStop: row['accountingStop'] == true,
        accountingReadError: row['accountingReadError'] == true,
        accountingKnownBeforeReadError: row['accountingKnownBeforeReadError'] as int? ?? 0,
      );
    }
    return restored;
  }

  Future<void> _checkpointParallelMember(String runId, StepOutcome result) => _checkpointLock.withLock(() async {
    final latest = await _repository.getById(runId);
    if (latest == null || latest.status != WorkflowRunStatus.running) return;
    final saved = latest.contextJson[_parallelSettled] as Map?;
    final row = {
      'taskId': ?result.task?.id,
      'outputs': result.outputs,
      'tokenCount': result.tokenCount,
      'tokenUsageComplete': result.tokenUsageComplete,
      'success': result.success,
      'outcome': ?result.outcome,
      'outcomeReason': ?result.outcomeReason,
      'error': ?result.error,
      if (result.executionError) 'executionError': true,
      if (result.awaitingApproval) 'awaitingApproval': true,
      if (result.accountingStop) 'accountingStop': true,
      if (result.pendingRead) ...{
        'accountingReadError': true,
        'accountingKnownBeforeReadError': result.accountingKnownBeforeReadError,
      },
    };
    final charge = result.checkpointTokens;
    await _repository.updateOwned(
      latest.copyWith(
        totalTokens: latest.totalTokens + charge,
        tokenUsageComplete: latest.tokenUsageComplete && result.tokenUsageComplete,
        contextJson: {
          ...latest.contextJson,
          _parallelSettled: {...?saved?.cast<String, dynamic>(), result.step.id: row},
          if (result.pendingRead)
            '_accounting.baseComplete': latest.contextJson['_accounting.baseComplete'] ?? latest.tokenUsageComplete,
        },
        updatedAt: DateTime.now(),
      ),
    );
  });

  void _mergeParallelResults(List<StepOutcome> results, WorkflowContext context) {
    for (final result in results) {
      _mergeStepResultIntoContext(
        context,
        result,
        fallbackStatus: result.success ? (result.task?.status.name ?? 'unknown') : result.failureStatus,
      );
    }
  }

  void _mergeStepResultIntoContext(WorkflowContext context, StepOutcome result, {String? fallbackStatus}) {
    final stepId = result.step.id;
    if (result.success) {
      context.remove('$stepId.error');
      context.remove('step.$stepId.outcome.reason');
    }
    context.merge(result.outputs);
    if (!result.outputs.containsKey('$stepId.status') && fallbackStatus != null) {
      context['$stepId.status'] = fallbackStatus;
    }
    if (!result.outputs.containsKey('$stepId.tokenCount')) {
      context['$stepId.tokenCount'] = result.tokenUsageComplete ? result.tokenCount : null;
    }
    if (result.outcome != null) {
      context['step.$stepId.outcome'] = result.outcome!;
    }
    if (result.outcomeReason != null && result.outcomeReason!.isNotEmpty) {
      context['step.$stepId.outcome.reason'] = result.outcomeReason!;
    }
    if (!result.success && result.error != null) {
      context['$stepId.error'] = result.error!;
    }
    final stepSessionId = result.task?.sessionId;
    if (stepSessionId != null) {
      context['$stepId.sessionId'] = stepSessionId;
    }
    _recordUnproducedKeys(context, result);
  }

  /// Records which declared outputs a terminally failed step never produced.
  ///
  /// The distinction that carries the safety is step *status*: a step skipped
  /// by design legitimately contributes nothing, and a gate reading its absent
  /// counter as 0 is right. A step that ran and failed is different — reading
  /// its absence as clean is how a stalled review let a remediation gate pass.
  /// This rides the context's system side so a workflow author's own keys can
  /// never collide with it or read it as data.
  void _recordUnproducedKeys(WorkflowContext context, StepOutcome result) {
    if (result.outcome != 'failed') return;
    final declared = result.step.outputs?.keys;
    if (declared == null || declared.isEmpty) return;
    final unproduced = declared.where((key) => !context.data.containsKey(key)).toList();
    if (unproduced.isEmpty) return;
    context.mergeSystemVariables({'$unproducedKeysSystemPrefix${result.step.id}': unproduced.join(',')});
  }

  String? _fallbackOutcomeFromTaskStatus(TaskStatus? status) => switch (status) {
    TaskStatus.accepted => 'succeeded',
    TaskStatus.failed || TaskStatus.rejected => 'failed',
    // Run-teardown interruption is a first-class outcome, never a failure:
    // every controller maps it to its interrupted/pause seam so the step
    // stays resumable. Agents cannot claim it – the <step-outcome> whitelist
    // (workflow_output_contract.dart) rejects 'cancelled', so this engine-side
    // mapping is its only producer.
    TaskStatus.cancelled => 'cancelled',
    _ => null,
  };

  Future<(String?, String?)> _resolveStepOutcome(WorkflowStep step, Task task, {required String runId}) async {
    final parsed = await _contextExtractor.extractStepOutcome(task, emitsOwnOutcome: step.emitsOwnOutcome);
    final forcedOutcome = _fallbackOutcomeFromTaskStatus(task.status);
    if (forcedOutcome == 'failed' || forcedOutcome == 'cancelled') {
      if (parsed != null && parsed.outcome != forcedOutcome) {
        WorkflowExecutor._log.warning(
          "Workflow step '${step.id}' reported outcome '${parsed.outcome}' but task ${task.id} "
          'finished with terminal status ${task.status.name}; overriding to $forcedOutcome',
        );
      }
      final failReason =
          (task.configJson['failReason'] as String?) ?? (task.configJson['errorSummary'] as String?) ?? parsed?.reason;
      return (forcedOutcome, failReason ?? task.status.name);
    }
    if (parsed != null) {
      return (parsed.outcome, parsed.reason);
    }

    final fallbackOutcome = forcedOutcome;
    if (fallbackOutcome == null) {
      return (null, null);
    }

    await _incrementOutcomeFallbackCounter();
    // ADR-022 (amended 0.20): the envelope is the standard path and this
    // marker the fallback, so reaching here means both were absent.
    WorkflowExecutor._log.warning(
      'Step outcome marker missing: run=$runId step=${step.id} '
      '(task ${task.id}, task status ${task.status.name})',
    );
    final failReason = task.configJson['failReason'] as String?;
    return (fallbackOutcome, failReason ?? task.status.name);
  }

  Future<void> _incrementOutcomeFallbackCounter() async {
    const key = 'workflow.outcome.fallback';
    final current = await _kvService.get(key);
    final next = (int.tryParse(current ?? '') ?? 0) + 1;
    await _kvService.set(key, next.toString());
  }

  Future<WorkflowRun> _transitionStepAwaitingApproval(
    WorkflowRun run,
    WorkflowStep step,
    WorkflowContext context, {
    required int stepIndex,
    required String reason,
  }) async {
    final requestedAt = DateTime.now().toIso8601String();
    context['${step.id}.approval.status'] = 'pending';
    context['${step.id}.approval.message'] = reason;
    context['${step.id}.approval.requested_at'] = requestedAt;

    final executionHold = context.executionSurfaceHold;
    final privateEntries = privateContextEntries(run.contextJson);
    if (executionHold != null) {
      privateEntries.remove(workflowApprovalInteractionContextKey);
      privateEntries.remove(workflowApprovedCandidateKey);
    }
    final awaitingApprovalRun = run.copyWith(
      status: WorkflowRunStatus.awaitingApproval,
      errorMessage: reason,
      currentStepIndex: executionHold?.publish == false ? stepIndex : stepIndex + 1,
      contextJson: {
        ...privateEntries,
        ...context.toJson(),
        if (executionHold != null) workflowExecutionSurfaceHoldKey: executionHold.toJson(),
        '${step.id}.approval.status': 'pending',
        '${step.id}.approval.message': reason,
        '${step.id}.approval.requested_at': requestedAt,
        '_approval.pending.stepId': step.id,
        '_approval.pending.stepIndex': stepIndex,
      },
      updatedAt: DateTime.now(),
    );
    await _persistRunAndContext(awaitingApprovalRun);
    _eventBus.fire(
      WorkflowApprovalRequestedEvent(
        runId: run.id,
        stepId: step.id,
        message: reason,
        timeoutSeconds: step.timeoutSeconds,
        timestamp: DateTime.now(),
      ),
    );
    _fireRunStatusChangedEvent(run: run, newStatus: WorkflowRunStatus.awaitingApproval, errorMessage: reason);
    return awaitingApprovalRun;
  }
}
