part of 'workflow_executor.dart';

/// Outcome of running the loop controller.
///
/// Top-level loops only use [halted] (`true` ⇒ the run paused/cancelled/failed
/// and was already transitioned; `false` ⇒ the loop completed and the executor
/// should advance). Nested (foreach-owned) loops additionally use [converged]
/// vs [failureMessage] / [needsReviewReason] / [interrupted] to let the
/// enclosing foreach iteration record a per-item result without failing the
/// whole run, and [tokensConsumed] to attribute the loop body's tokens to
/// that iteration.
class WorkflowLoopExecutionResult {
  /// The run was paused/cancelled/failed and the caller must stop.
  final bool halted;

  /// The loop's exit (or entry-skip) gate was satisfied – a clean exit.
  final bool converged;

  /// Set when a nested loop ends without converging (max iterations reached or
  /// a body step failed); the enclosing foreach records the iteration failure.
  final String? failureMessage;

  /// Set when a nested loop exhausts and should pause for review instead of failing.
  final String? needsReviewReason;

  /// Set when a nested loop body task was cancelled and should resume from its checkpoint.
  final bool interrupted;

  /// The enclosing item owns the retry cursor and the pending usage receipt.
  final StepOutcome? accountingFailure;

  /// Tokens consumed by the loop body, for per-iteration attribution.
  final int tokensConsumed;
  final bool tokenUsageComplete;

  const new({
    this.halted = false,
    this.converged = false,
    this.failureMessage,
    this.needsReviewReason,
    this.interrupted = false,
    this.accountingFailure,
    this.tokensConsumed = 0,
    this.tokenUsageComplete = true,
  });
}

String _nestedLoopKeyBase(String loopId, String foreachId, int index) => '_loop.$loopId.foreach.$foreachId[$index]';

/// Per-iteration scope for a loop nested inside a `foreach` body.
///
/// The loop controller runs against the iteration's `iterContext`; resume
/// coordinates and a body-output snapshot are persisted into [runContext]
/// under `_loop.<loopId>.foreach.<foreachStepId>[<iterIndex>].*` (never the
/// global `_loop.current.*`), and [persist] flushes the enclosing foreach
/// progress so checkpoints survive after every body step.
class _NestedLoopScope {
  final String foreachStepId;
  final int iterIndex;

  /// IDs of all the enclosing foreach's children, for the foreach-scope budget basis.
  final List<String> childStepIds;
  final WorkflowContext runContext;
  final Future<void> Function() persist;
  final void Function(StepOutcome, int) checkpointGap;
  final bool Function()? isCancelled;

  /// The enclosing foreach iteration's map context, so loop body tasks carry
  /// the item index (display grouping + per-item attribution).
  final MapContext? mapContext;

  /// The enclosing foreach controller's resolved `max_parallel`, so loop body
  /// steps resolve the same worktree scope (per-map-item) as sibling children.
  final int? enclosingMaxParallel;

  /// Records the enclosing foreach iteration's first task id for attribution.
  final void Function(String taskId)? onFirstTaskCreated;

  const new({
    required this.foreachStepId,
    required this.iterIndex,
    required this.childStepIds,
    required this.runContext,
    required this.persist,
    required this.checkpointGap,
    this.isCancelled,
    this.mapContext,
    this.enclosingMaxParallel,
    this.onFirstTaskCreated,
  });

  String keyBase(String loopId) => _nestedLoopKeyBase(loopId, foreachStepId, iterIndex);
}

/// Runs loop nodes, including checkpoints and convergence policy.
extension WorkflowExecutorLoopStepRunner on WorkflowExecutor {
  /// Dispatches a `loop`-type child step of a `foreach` iteration.
  ///
  /// Runs the loop controller against the iteration's [iterContext] so review
  /// outputs and gate evaluation stay inside the iteration. Resume coordinates
  /// + a body snapshot are restored from [scope.runContext] before running.
  /// Returns a synthesized [StepOutcome] (no review outputs leak; the loop step
  /// declares no `outputs:`), or `null` when the run was halted (cancel/pause).
  Future<StepOutcome?> _executeNestedLoopStep(
    WorkflowRun run,
    WorkflowDefinition definition,
    WorkflowStep loopStep,
    WorkflowContext iterContext, {
    required _NestedLoopScope scope,
    required String? activeWorkspaceRoot,
  }) async {
    final loop = definition.loops.firstWhere(
      (l) => l.id == loopStep.id,
      orElse: () => throw StateError('Foreach-nested loop "${loopStep.id}" missing from definition snapshot'),
    );
    final base = scope.keyBase(loop.id);
    final startIteration = (scope.runContext['$base.iteration'] as int?) ?? 1;
    final startStepId = scope.runContext['$base.stepId'] as String?;
    // A failed loop can retry from the beginning with its previous charge still in the child counter.
    final childTokens = '${loopStep.id}[${scope.iterIndex}].tokenCount';
    final startTokens = (scope.runContext['$base.tokens'] as int?) ?? (scope.runContext[childTokens] as int?) ?? 0;
    scope.runContext.remove(childTokens);
    // Restore completed body-step outputs of an in-flight iteration so a
    // resumed re-review step sees the prior remediation outputs.
    final snapshot = scope.runContext['$base.iterData'];
    if (snapshot is Map) {
      snapshot.forEach((key, value) => iterContext['$key'] = value);
    }

    final result = await _executeLoop(
      run,
      definition,
      loop,
      iterContext,
      activeWorkspaceRoot: activeWorkspaceRoot,
      isCancelled: scope.isCancelled,
      startFromIteration: startIteration,
      startFromStepId: startStepId,
      startFromTokens: startTokens,
      onRunUpdated: (_) {},
      nested: scope,
    );

    if (result.halted) {
      if (!result.tokenUsageComplete) {
        scope.runContext['${loopStep.id}[${scope.iterIndex}].tokenCount'] = null;
        await scope.persist();
      }
      return null;
    }
    if (result.accountingFailure case final body?) {
      return StepOutcome(
        step: loopStep,
        task: body.task,
        tokenCount: result.tokensConsumed,
        tokenUsageComplete: false,
        accountingStop: true,
        accountingReadError: body.accountingReadError,
        accountingKnownBeforeReadError: result.tokensConsumed,
        success: false,
        error: body.error,
        outcome: body.outcome,
        outcomeReason: body.outcomeReason,
      );
    }
    StepOutcome nestedOutcome({
      required bool success,
      required String outcome,
      String? reason,
      bool requiresDependencyHold = false,
    }) => StepOutcome(
      step: loopStep,
      task: null,
      outputs: const {},
      tokenCount: result.tokensConsumed,
      tokenUsageComplete: result.tokenUsageComplete,
      success: success,
      error: outcome == 'needsInput' || outcome == 'failed' ? reason : null,
      outcome: outcome,
      outcomeReason: reason,
      requiresDependencyHold: requiresDependencyHold,
    );
    if (result.converged) {
      return nestedOutcome(success: true, outcome: 'completed');
    }
    if (result.interrupted) {
      return nestedOutcome(
        success: false,
        outcome: 'cancelled',
        reason: 'Nested loop interrupted by cancelled body task; resume re-runs the cancelled step.',
      );
    }
    // Non-converged: drop the per-iteration resume snapshot so no nested-loop
    // state survives the iteration.
    _clearNestedLoopCheckpoint(scope, loop);
    await scope.persist();
    if (result.needsReviewReason != null) {
      return nestedOutcome(
        success: false,
        outcome: 'needsInput',
        reason: result.needsReviewReason,
        requiresDependencyHold: true,
      );
    }
    return nestedOutcome(success: false, outcome: 'failed', reason: result.failureMessage);
  }

  void _writeNestedLoopCheckpoint(
    _NestedLoopScope scope,
    WorkflowLoop loop,
    WorkflowContext iterContext, {
    required int iteration,
    required String? nextStepId,
    required int tokens,
  }) {
    final base = scope.keyBase(loop.id);
    scope.runContext['$base.iteration'] = iteration;
    scope.runContext['$base.stepId'] = nextStepId;
    scope.runContext['$base.tokens'] = tokens;
    scope.runContext['$base.iterData'] = Map<String, dynamic>.from(iterContext.data);
  }

  void _clearNestedLoopCheckpoint(_NestedLoopScope scope, WorkflowLoop loop) {
    final base = scope.keyBase(loop.id);
    scope.runContext.remove('$base.iteration');
    scope.runContext.remove('$base.stepId');
    scope.runContext.remove('$base.tokens');
    scope.runContext.remove('$base.iterData');
  }

  Future<WorkflowLoopExecutionResult> _executeLoop(
    WorkflowRun run,
    WorkflowDefinition definition,
    WorkflowLoop loop,
    WorkflowContext context, {
    required String? activeWorkspaceRoot,
    bool Function()? isCancelled,
    int startFromIteration = 1,
    String? startFromStepId,
    int startFromTokens = 0,
    required void Function(WorkflowRun) onRunUpdated,
    _NestedLoopScope? nested,
  }) async {
    var loopTokens = startFromTokens;
    var loopUsageComplete = !context.data.entries.any(
      (entry) => entry.key.endsWith('.tokenCount') && entry.value == null,
    );
    var gatePassed = false;
    var resumeStepId = startFromStepId;
    final loopStartStepId = loop.steps.first;
    final loopStartStepIndex = definition.steps.indexWhere((step) => step.id == loopStartStepId);
    WorkflowLoopExecutionResult loopResult({
      bool halted = false,
      StepOutcome? accountingFailure,
      bool converged = false,
      bool interrupted = false,
      String? failureMessage,
      String? needsReviewReason,
    }) => WorkflowLoopExecutionResult(
      halted: halted,
      accountingFailure: accountingFailure,
      converged: converged,
      interrupted: interrupted,
      failureMessage: failureMessage,
      needsReviewReason: needsReviewReason,
      tokensConsumed: loopTokens,
      tokenUsageComplete: loopUsageComplete,
    );
    WorkflowLoopExecutionResult? cancellationAfterStep(WorkflowStep step, int iteration) {
      if (isCancelled?.call() != true) return null;
      WorkflowExecutor._log.info(
        "Workflow '${run.id}' cancelled in loop '${loop.id}' iter $iteration after step '${step.id}'",
      );
      return loopResult(halted: true);
    }

    // Top-level loops fail the whole run; a nested loop reports the failure up
    // so the enclosing foreach iteration records it without failing the run.
    Future<WorkflowLoopExecutionResult> failLoop(String message) async {
      if (nested == null) {
        await _failRun(run, message);
        return loopResult(halted: true);
      }
      return loopResult(failureMessage: message);
    }

    Future<WorkflowLoopExecutionResult> Function()? pendingLoopExit;

    iterationLoop:
    for (var iteration = startFromIteration; iteration <= loop.maxIterations; iteration++) {
      if (isCancelled?.call() ?? false) {
        WorkflowExecutor._log.info("Workflow '${run.id}' cancelled during loop '${loop.id}'");
        return loopResult(halted: true);
      }

      context.setLoopIteration(loop.id, iteration);
      if (nested == null) {
        run = run.copyWith(
          executionCursor: WorkflowExecutionCursor.loop(
            loopId: loop.id,
            stepIndex: loopStartStepIndex >= 0 ? loopStartStepIndex : 0,
            iteration: iteration,
            stepId: resumeStepId,
          ),
          contextJson: {
            ...run.contextJson,
            '_loop.current.id': loop.id,
            '_loop.current.iteration': iteration,
            if (resumeStepId == null) '_loop.current.stepId': null,
          },
          updatedAt: DateTime.now(),
        );
        await _repository.updateOwned(run);
        onRunUpdated(run);
      } else {
        _writeNestedLoopCheckpoint(
          nested,
          loop,
          context,
          iteration: iteration,
          nextStepId: resumeStepId,
          tokens: loopTokens,
        );
        await nested.persist();
      }

      // A body cursor means the round already passed its gate. Earlier steps may have changed the gate's inputs.
      final entryGate = resumeStepId == null ? loop.entryGate?.trim() : null;
      if (entryGate != null && entryGate.isNotEmpty && !_gateEvaluator.evaluate(entryGate, context)) {
        gatePassed = true;
        WorkflowExecutor._log.info("Loop '${loop.id}' skipped: entry gate failed before iteration $iteration");
        // A top-level loop that never enters leaves its body steps with no task
        // and no outcome marker — indistinguishable from "not started" to the
        // digest/UI observers that read `step.<id>.outcome`. Mark them skipped
        // (mirroring step-level entryGate skips) so the shared status mapper
        // renders them as skipped with the gate as the reason. Guarded to the
        // genuine never-entered case: top-level only (a nested loop must not
        // leak body keys to run context), the very first iteration, and not a
        // mid-iteration resume — a later-iteration gate-false is a convergence
        // exit whose body steps already ran.
        if (nested == null && iteration == 1) {
          for (final bodyStepId in loop.steps) {
            context['step.$bodyStepId.outcome'] = 'skipped';
            context['step.$bodyStepId.outcome.reason'] = entryGate;
            context['$bodyStepId.tokenCount'] = 0;
          }
        }
        _fireLoopIterationCompletedEvent(run, loop, iteration: iteration, gateResult: false);
        break;
      }

      for (var loopStepIndex = 0; loopStepIndex < loop.steps.length; loopStepIndex++) {
        final stepId = loop.steps[loopStepIndex];
        if (resumeStepId != null && stepId != resumeStepId) {
          WorkflowExecutor._log.fine(
            "Workflow '${run.id}': skipping completed loop step '$stepId' "
            "(resuming from '$resumeStepId')",
          );
          continue;
        }
        resumeStepId = null;

        if (isCancelled?.call() ?? false) {
          WorkflowExecutor._log.info("Workflow '${run.id}' cancelled in loop '${loop.id}' iter $iteration");
          return loopResult(halted: true);
        }

        final step = definition.steps.firstWhere((s) => s.id == stepId);
        final stepIndex = definition.steps.indexOf(step);

        if (step.parallel) {
          WorkflowExecutor._log.warning(
            "Step '${step.id}' has parallel:true but is inside loop '${loop.id}' — "
            'executing sequentially (parallel flag ignored in loops)',
          );
        }

        final skippedRun = await _skipDueToEntryGate(run, step, stepIndex, context, runContext: nested?.runContext);
        if (skippedRun != null) {
          run = skippedRun;
          onRunUpdated(run);
          continue;
        }

        final refreshedRun = await _repository.getById(run.id) ?? run;
        run = refreshedRun;
        onRunUpdated(run);
        if (definition.maxTokens != null && !run.tokenUsageComplete) {
          return failLoop("Workflow accounting unavailable during loop '${loop.id}'");
        }
        // The local accumulator replaces this nested loop's saved checkpoint and any prior child count.
        final budgetBasisTokens = nested == null
            ? 0
            : loopTokens +
                  workflow_budget_monitor.foreachScopeConsumedTokens(
                    nested.runContext.data,
                    foreachStepId: nested.foreachStepId,
                    childStepIds: nested.childStepIds,
                    excludeKeys: {'${nested.keyBase(loop.id)}.tokens', '${loop.id}[${nested.iterIndex}].tokenCount'},
                  );
        run = await _checkWorkflowBudgetWarning(run, definition, additionalTokens: budgetBasisTokens);
        onRunUpdated(run);
        if (_workflowBudgetExceeded(run, definition, additionalTokens: budgetBasisTokens)) {
          final msg = "Workflow budget exceeded during loop '${loop.id}'";
          WorkflowExecutor._log.info("Workflow '${run.id}': $msg");
          return failLoop(msg);
        }

        if (nested == null) {
          run = run.copyWith(
            executionCursor: WorkflowExecutionCursor.loop(
              loopId: loop.id,
              stepIndex: stepIndex,
              iteration: iteration,
              stepId: stepId,
            ),
            contextJson: {
              ...run.contextJson,
              '_loop.current.id': loop.id,
              '_loop.current.iteration': iteration,
              '_loop.current.stepId': stepId,
            },
            updatedAt: DateTime.now(),
          );
          await _repository.updateOwned(run);
          onRunUpdated(run);
        } else {
          _writeNestedLoopCheckpoint(
            nested,
            loop,
            context,
            iteration: iteration,
            nextStepId: stepId,
            tokens: loopTokens,
          );
          await nested.persist();
        }

        final result = await _executeStep(
          run,
          definition,
          step,
          context,
          activeWorkspaceRoot: activeWorkspaceRoot,
          stepIndex: stepIndex,
          loopId: loop.id,
          loopIteration: iteration,
          mapCtx: nested?.mapContext,
          enclosingMaxParallel: nested?.enclosingMaxParallel,
          onFirstTaskCreated: nested?.onFirstTaskCreated,
          // A nested loop never promotes mid-body: the enclosing foreach
          // iteration owns promotion after the loop converges.
          promoteAfterSuccess: nested != null
              ? false
              : _isLastBranchTouchingStepInScope(
                  definition,
                  step,
                  loop.steps
                      .skip(loopStepIndex + 1)
                      .map((id) => definition.steps.firstWhere((candidate) => candidate.id == id)),
                ),
        );
        if (result == null) {
          return loopResult(halted: true);
        }
        loopTokens += result.checkpointTokens;
        loopUsageComplete = loopUsageComplete && result.tokenUsageComplete;

        if (!result.success) {
          final failMsg = "Loop '${loop.id}' step '${step.name}' failed in iteration $iteration";
          WorkflowExecutor._log.info("Workflow '${run.id}': $failMsg");

          if (result.settlement == _StepSettlement.accountingStop) {
            _mergeStepResultIntoContext(context, result, fallbackStatus: result.failureStatus);
            // Foreach owns this gap until reconciliation. A duplicate null in
            // the iteration snapshot would survive even after the read succeeds.
            if (nested != null && result.pendingRead) context.remove('${step.id}.tokenCount');
            run = await _persistLoopStepProgress(
              run,
              definition,
              loop,
              context,
              nested,
              iteration: iteration,
              loopStepIndex: loopStepIndex,
              outcome: result,
              loopTokens: loopTokens,
              loopStartStepIndex: loopStartStepIndex,
              stepIndex: stepIndex,
              onRunUpdated: onRunUpdated,
            );
            if (nested != null) return loopResult(accountingFailure: result);
            _fireStepOutcome(run, result, stepIndex: stepIndex, totalSteps: definition.steps.length);
            return failLoop(result.error ?? 'Workflow accounting unavailable');
          }

          // Teardown interruption is checked before `onError: continue` (and
          // every other policy branch): continuing would dispatch the next
          // task mid-teardown. Keep the pre-step checkpoint/cursor (written
          // above, before _executeStep): it already points at this step with
          // the pre-step token total, so resume re-runs the cancelled step
          // fresh and its partial attempt is not charged – consistent with the
          // crash-resume path.
          if (result.settlement == _StepSettlement.interrupted) {
            WorkflowExecutor._log.info(
              "Workflow '${run.id}': loop '${loop.id}' interrupted by cancelled step '${step.id}' "
              'in iteration $iteration',
            );
            if (nested != null) {
              // The foreach cancelled branch drops the per-child tokenCount
              // key, so the checkpoint stays the single budget source
              // (never-overlap invariant).
              return loopResult(interrupted: true);
            }
            // Persist the outcome and fire the step event before pausing so
            // observers (digest, live console) classify the step interrupted,
            // matching the plain-step and foreach scopes.
            _mergeStepResultIntoContext(context, result, fallbackStatus: 'cancelled');
            run = run.copyWith(
              contextJson: {...privateContextEntries(run.contextJson), ...context.toJson()},
              updatedAt: DateTime.now(),
            );
            await _persistRunAndContext(run);
            onRunUpdated(run);
            _fireStepOutcome(run, result, stepIndex: stepIndex, totalSteps: definition.steps.length);
            await _pauseRun(
              run,
              "Step '${step.id}' was interrupted by task cancellation; resume re-runs it from its checkpoint.",
            );
            return loopResult(halted: true);
          }

          if (_errorPolicyFor(result) == OnErrorPolicy.continueWorkflow) {
            _mergeStepResultIntoContext(context, result, fallbackStatus: 'failed');
            run = await _persistLoopStepProgress(
              run,
              definition,
              loop,
              context,
              nested,
              iteration: iteration,
              loopStepIndex: loopStepIndex,
              outcome: result,
              loopTokens: loopTokens,
              loopStartStepIndex: loopStartStepIndex,
              stepIndex: stepIndex,
              onRunUpdated: onRunUpdated,
            );
            _fireStepCompletedEvent(
              run: run,
              step: step,
              stepIndex: stepIndex,
              totalSteps: definition.steps.length,
              taskId: result.task?.id ?? '',
              success: false,
              reason: result.outcomeReason ?? result.error,
              tokenCount: result.tokenCount,
              tokenUsageComplete: result.tokenUsageComplete,
            );
            final cancelledResult = cancellationAfterStep(step, iteration);
            if (cancelledResult != null) {
              return cancelledResult;
            }
            continue;
          }

          _mergeStepResultIntoContext(context, result, fallbackStatus: 'failed');
          if (nested == null) {
            run = run.copyWith(
              totalTokens: run.totalTokens + result.checkpointTokens,
              tokenUsageComplete: run.tokenUsageComplete && result.tokenUsageComplete,
              contextJson: {...privateContextEntries(run.contextJson), ...context.toJson()},
              updatedAt: DateTime.now(),
            );
            await _persistRunAndContext(run);
            onRunUpdated(run);
          } else {
            await nested.persist();
          }
          _fireStepCompletedEvent(
            run: run,
            step: step,
            stepIndex: stepIndex,
            totalSteps: definition.steps.length,
            taskId: result.task?.id ?? '',
            success: false,
            reason: result.outcomeReason ?? result.error,
            tokenCount: result.tokenCount,
            tokenUsageComplete: result.tokenUsageComplete,
          );

          if (result.awaitingApproval) {
            pendingLoopExit = () async {
              run = await _transitionStepAwaitingApproval(
                run,
                step,
                context,
                stepIndex: stepIndex,
                reason: result.outcomeReason ?? failMsg,
              );
              return loopResult(halted: true);
            };
          } else if (_errorPolicyFor(result) == OnErrorPolicy.pause) {
            pendingLoopExit = () async {
              await _pauseRun(run, result.error ?? failMsg);
              return loopResult(halted: true);
            };
          } else {
            pendingLoopExit = () => failLoop(failMsg);
          }
          break iterationLoop;
        }

        _mergeStepResultIntoContext(context, result, fallbackStatus: result.task?.status.name ?? 'completed');
        run = await _persistLoopStepProgress(
          run,
          definition,
          loop,
          context,
          nested,
          iteration: iteration,
          loopStepIndex: loopStepIndex,
          outcome: result,
          loopTokens: loopTokens,
          loopStartStepIndex: loopStartStepIndex,
          stepIndex: stepIndex,
          onRunUpdated: onRunUpdated,
        );

        _fireStepCompletedEvent(
          run: run,
          step: step,
          stepIndex: stepIndex,
          totalSteps: definition.steps.length,
          taskId: result.task?.id ?? '',
          success: result.success,
          tokenCount: result.tokenCount,
          tokenUsageComplete: result.tokenUsageComplete,
        );

        final cancelledResult = cancellationAfterStep(step, iteration);
        if (cancelledResult != null) {
          return cancelledResult;
        }
      }

      if (_gateEvaluator.evaluate(loop.exitGate, context)) {
        gatePassed = true;
        WorkflowExecutor._log.info("Loop '${loop.id}' completed: exit gate passed at iteration $iteration");
        _fireLoopIterationCompletedEvent(run, loop, iteration: iteration, gateResult: true);
        break;
      }

      _fireLoopIterationCompletedEvent(run, loop, iteration: iteration, gateResult: false);

      if (nested == null) {
        run = run.copyWith(
          contextJson: {...privateContextEntries(run.contextJson), ...context.toJson()},
          updatedAt: DateTime.now(),
        );
        await _persistRunAndContext(run);
        onRunUpdated(run);
      } else {
        // Advance the checkpoint to the next iteration's first step; the
        // foreach persist flushes the run-level context.
        _writeNestedLoopCheckpoint(
          nested,
          loop,
          context,
          iteration: iteration + 1,
          nextStepId: null,
          tokens: loopTokens,
        );
        await nested.persist();
      }
      resumeStepId = null;
    }

    if (!gatePassed && pendingLoopExit == null) {
      final fallThroughOnExhaustion = loop.onMaxIterations == WorkflowLoop.onMaxIterationsContinue && nested == null;
      final escalateOnExhaustion = loop.onMaxIterations == WorkflowLoop.onMaxIterationsEscalate && nested != null;
      if (nested == null) {
        final loopAnchorIndex = loopStartStepIndex >= 0 ? loopStartStepIndex : run.currentStepIndex;
        run = run.copyWith(
          currentStepIndex: fallThroughOnExhaustion ? run.currentStepIndex : loopAnchorIndex,
          executionCursor: fallThroughOnExhaustion
              ? null
              : WorkflowExecutionCursor.loop(
                  loopId: loop.id,
                  stepIndex: loopAnchorIndex,
                  iteration: loop.maxIterations + 1,
                ),
          contextJson: {
            for (final e in run.contextJson.entries)
              if (!e.key.startsWith('_loop.current')) e.key: e.value,
            ...context.toJson(),
          },
          updatedAt: DateTime.now(),
        );
        // Persist the exhausted cursor with the failed status in failLoop.
        // A crash before that write can still recover at the running loop.
        if (fallThroughOnExhaustion) {
          await _persistRunAndContext(run);
          onRunUpdated(run);
        }
      }

      pendingLoopExit = () async {
        if (fallThroughOnExhaustion) {
          WorkflowExecutor._log.info(
            "Workflow '${run.id}': loop '${loop.id}' reached max iterations (${loop.maxIterations}); "
            'onMaxIterations=continue – advancing to the next step.',
          );
          return loopResult(converged: true);
        }

        final baseMsg = workflowLoopExhaustionMessage(loop);
        if (escalateOnExhaustion) {
          final residual = _loopResidualFindingsDetail(context, const [_gatingFindingsCount]);
          final msg = residual == null ? baseMsg : '$baseMsg $residual';
          WorkflowExecutor._log.info(
            "Workflow '${run.id}': $msg; onMaxIterations=escalate – recording needsInput for review.",
          );
          return loopResult(needsReviewReason: msg);
        }
        WorkflowExecutor._log.info("Workflow '${run.id}': $baseMsg");
        if (nested != null) return failLoop(baseMsg);
        final outcome = await _settleLoopCap(run, definition, loop, context);
        run = run.copyWith(contextJson: {...run.contextJson, ...context.toJson()});
        return failLoop('$baseMsg. $outcome');
      };
    }

    if (pendingLoopExit != null) return pendingLoopExit();

    if (nested == null) {
      run = run.copyWith(
        executionCursor: null,
        contextJson: {
          for (final e in run.contextJson.entries)
            if (!e.key.startsWith('_loop.current')) e.key: e.value,
          ...context.toJson(),
        },
        updatedAt: DateTime.now(),
      );
      await _repository.updateOwned(run);
      onRunUpdated(run);
    } else {
      // Converged: drop the per-iteration resume coordinates + snapshot so no
      // nested-loop state (and no bare review keys) survives the iteration.
      _clearNestedLoopCheckpoint(nested, loop);
      await nested.persist();
    }

    return loopResult(converged: true);
  }

  /// Pushes the work of a run failing at [loop]'s cap when its policy and publish choice ask for it, and says what the
  /// run leaves behind: the gating findings, the branch and what became of the push.
  Future<String> _settleLoopCap(
    WorkflowRun run,
    WorkflowDefinition definition,
    WorkflowLoop loop,
    WorkflowContext context,
  ) async {
    final countKeys = GateEvaluator.leafConditions(loop.exitGate)
        .map(GateEvaluator.referencedKey)
        .nonNulls
        .where((key) => key == _gatingFindingsCount || key.endsWith('.$_gatingFindingsCount'))
        .toSet();
    final findings = _loopResidualFindingsDetail(context, countKeys);
    final branch = await _workBranch(run, context);
    final work = 'The work is on branch "$branch"';

    String leftBehind = branch.isEmpty ? '' : '$work.';
    if (loop.onMaxIterations == WorkflowLoop.onMaxIterationsFailAndPush &&
        WorkflowPublishChoice.of(context) == WorkflowPublishChoice.publish) {
      await _requireRunning(run);
      final result = await workflow_git_lifecycle.publishWorkBranch(
        run: run,
        definition: definition,
        context: context,
        turnAdapter: _turnAdapter,
        workflowProjectId: _workflowProjectId,
        branch: branch,
        repository: _repository,
        pushOnly: true,
      );
      // A held push stays unpushed: a person who finishes the branch by hand reviews it, so the run waits for no one.
      leftBehind = switch (result.status) {
        WorkflowPublishStatus.success ||
        WorkflowPublishStatus.manual => '$work, pushed to "${result.remote}" without a pull request.',
        WorkflowPublishStatus.unchanged => '$work. There were no changes to push.',
        WorkflowPublishStatus.held =>
          '$work. Its push was held for review and the branch stays local: it changes ${result.heldPaths.join(', ')}.',
        WorkflowPublishStatus.failed =>
          '$work. Its push failed and the branch stays local: ${result.error ?? 'unknown error'}',
      };
    }
    return [
      if (findings != null) workflow_git_lifecycle.asSentence(findings),
      if (leftBehind.isNotEmpty) workflow_git_lifecycle.asSentence(leftBehind),
      'Correct the failure ${branch.isEmpty ? '' : 'on that branch '}and start a new run.',
    ].join(' ');
  }

  Future<WorkflowRun> _persistLoopStepCheckpoint(
    WorkflowRun run,
    WorkflowContext context, {
    required String loopId,
    required int iteration,
    required String? nextStepId,
    required int nextStepIndex,
  }) async {
    final updatedRun = run.copyWith(
      executionCursor: WorkflowExecutionCursor.loop(
        loopId: loopId,
        stepIndex: nextStepIndex,
        iteration: iteration,
        stepId: nextStepId,
      ),
      contextJson: {
        ...privateContextEntries(run.contextJson),
        ...context.toJson(),
        '_loop.current.id': loopId,
        '_loop.current.iteration': iteration,
        '_loop.current.stepId': nextStepId,
      },
      updatedAt: DateTime.now(),
    );
    await _persistRunAndContext(updatedRun);
    return updatedRun;
  }

  Future<WorkflowRun> _persistLoopStepProgress(
    WorkflowRun run,
    WorkflowDefinition definition,
    WorkflowLoop loop,
    WorkflowContext context,
    _NestedLoopScope? nested, {
    required int iteration,
    required int loopStepIndex,
    required StepOutcome outcome,
    required int loopTokens,
    required int loopStartStepIndex,
    required int stepIndex,
    required void Function(WorkflowRun) onRunUpdated,
  }) async {
    final nextStepId =
        (outcome.accountingStop && !outcome.settledPendingSuccess) ||
            (!outcome.success && outcome.executionError && _errorPolicyFor(outcome) != OnErrorPolicy.continueWorkflow)
        ? outcome.step.id
        : loopStepIndex + 1 < loop.steps.length
        ? loop.steps[loopStepIndex + 1]
        : null;
    // Null starts a round, so a settled round needs a value that names no step: a resume then goes to its exit gate.
    final resumeStepId = nextStepId ?? '';
    if (nested != null) {
      _writeNestedLoopCheckpoint(
        nested,
        loop,
        context,
        iteration: iteration,
        nextStepId: resumeStepId,
        tokens: loopTokens,
      );
      // A restart can observe this cursor before control returns to the foreach child.
      if (outcome.accountingStop) nested.checkpointGap(outcome, loopTokens);
      await nested.persist();
      return run;
    }

    final updatedRun = run.copyWith(
      totalTokens: run.totalTokens + outcome.checkpointTokens,
      contextJson: outcome.pendingRead ? {...run.contextJson, ...outcome.pendingAccounting(run)} : run.contextJson,
      tokenUsageComplete: run.tokenUsageComplete && outcome.tokenUsageComplete,
      updatedAt: DateTime.now(),
    );
    final nextStepIndex = nextStepId == null
        ? (loopStartStepIndex >= 0 ? loopStartStepIndex : stepIndex)
        : definition.steps.indexWhere((candidate) => candidate.id == nextStepId);
    final persistedRun = await _persistLoopStepCheckpoint(
      updatedRun,
      context,
      loopId: loop.id,
      iteration: iteration,
      nextStepId: resumeStepId,
      nextStepIndex: nextStepIndex >= 0 ? nextStepIndex : stepIndex,
    );
    onRunUpdated(persistedRun);
    return persistedRun;
  }

  void _fireLoopIterationCompletedEvent(
    WorkflowRun run,
    WorkflowLoop loop, {
    required int iteration,
    required bool gateResult,
  }) {
    _eventBus.fire(
      LoopIterationCompletedEvent(
        runId: run.id,
        loopId: loop.id,
        iteration: iteration,
        maxIterations: loop.maxIterations,
        gateResult: gateResult,
        timestamp: DateTime.now(),
      ),
    );
  }
}

const _gatingFindingsCount = 'gating_findings_count';

/// Builds the residual-findings sentence for a loop that ran out of iterations.
///
/// [countKeys] name the counts to report, by convention [_gatingFindingsCount] alone or behind a step prefix; several
/// are listed with their total. `review_report_path` is a review-report *path* (key-per-concept convention), so a
/// single count's is labeled as a report pointer, never as findings prose. A loop without these keys gets the bare
/// exhaustion message.
String? _loopResidualFindingsDetail(WorkflowContext context, Iterable<String> countKeys) {
  final counts = {for (final key in countKeys) key: ?int.tryParse('${context[key]}')};
  final total = counts.values.fold(0, (sum, count) => sum + count);
  final perKey = counts.length > 1
      ? ' (${counts.entries.map((entry) => '${entry.key}: ${entry.value}').join(', ')})'
      : '';
  final countText = total > 0 ? '$total gating finding${total == 1 ? ' remains' : 's remain'}$perKey' : null;
  final rawPath = countKeys.length == 1
      ? context[countKeys.single.replaceFirst(RegExp('$_gatingFindingsCount\$'), 'review_report_path')]
      : null;
  final path = rawPath is String && rawPath.trim().isNotEmpty ? scrubAgentReportedText(rawPath) : null;
  if (countText == null && path == null) return null;
  if (countText == null) return 'Residual findings report: $path';
  if (path == null) return '$countText.';
  return '$countText; report: $path';
}
