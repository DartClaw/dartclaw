part of 'workflow_executor.dart';

final class _WorkflowCheckpointLock with SequentialLock;

/// Shared helper methods used by extracted workflow runners.
extension WorkflowExecutorHelpers on WorkflowExecutor {
  Map<String, OutputConfig> _inputConfigsFor(WorkflowDefinition definition, List<String> keys) {
    if (keys.isEmpty) return const {};
    final perDefinition = _inputConfigCache[definition] ??= <String, Map<String, OutputConfig>>{};
    final cacheKey = keys.join('\x00');
    return perDefinition.putIfAbsent(cacheKey, () => SkillPromptBuilder.collectInputConfigs(definition.steps, keys));
  }

  /// Resolved values for a step's inputs plus workflow variables used
  /// by auto-framing.
  ///
  /// Context inputs render missing entries as `''` so the auto-frame pass can
  /// drop an `_(empty)_` placeholder per the shared convention. Workflow
  /// variables only participate when they have a bound or default value –
  /// null-valued variables are intentionally omitted so they do not render as
  /// `_(empty)_`.
  Map<String, Object?> _resolvedInputValuesFor(
    WorkflowStep step,
    WorkflowDefinition definition,
    WorkflowContext context,
  ) {
    final values = <String, Object?>{for (final key in step.inputs) key: context[key] ?? ''};
    for (final entry in definition.variables.entries) {
      if (values.containsKey(entry.key)) continue;
      final resolved = context.variable(entry.key) ?? entry.value.defaultValue;
      if (resolved != null) values[entry.key] = resolved;
    }
    return values;
  }

  // Workflow-level `variables` are opt-in per step. Only names listed in
  // `step.workflowVariables` are auto-framed as `<NAME>{value}</NAME>` blocks
  // on that step's prompt. Undeclared variables never reach unrelated steps
  // (e.g. FEATURE must not land on unrelated steps). `inputs`
  // remains the declarative channel for upstream step outputs and is still
  // auto-framed by SkillPromptBuilder when `autoFrameContext` is true.
  List<String> _autoFrameVariableNames(WorkflowStep step) => step.workflowVariables;

  /// The gate whose in-flight request-changes round re-enters [step], or `null`.
  WorkflowStep? _revisionGateFor(WorkflowRun run, WorkflowDefinition definition, WorkflowStep step) {
    final gateId = run.contextJson[workflowRevisionContextKey];
    if (gateId is! String) return null;
    return definition.steps.where((candidate) => candidate.id == gateId && candidate.revise == step.id).firstOrNull;
  }

  /// Returns an updated [WorkflowRun] when [step].entryGate evaluates false.
  ///
  /// Unlike [WorkflowStep.gate], entryGate does not pause the run on false; it
  /// is a clean skip. The skip outcome is written both to the in-memory
  /// [context] and to `run.contextJson` so later observers can distinguish a
  /// skipped step from "current step with no task yet".
  Future<WorkflowRun?> _skipDueToEntryGate(
    WorkflowRun run,
    WorkflowStep step,
    int stepIndex,
    WorkflowContext context, {
    WorkflowContext? runContext,
    int? checkpointStepIndex,
  }) async {
    final expr = step.entryGate;
    if (expr == null || expr.trim().isEmpty) return null;
    final passes = _gateEvaluator.evaluate(expr, context);
    if (passes) return null;

    final outcomeKey = 'step.${step.id}.outcome';
    final reasonKey = 'step.${step.id}.outcome.reason';
    final skipped = <String, dynamic>{outcomeKey: 'skipped', reasonKey: expr, '${step.id}.tokenCount': 0};
    context.merge(skipped);

    WorkflowExecutor._log.info("Workflow '${run.id}': step '${step.id}' skipped: entryGate='$expr' evaluated false");

    return _checkpointLock.withLock(() async {
      final latest = await _repository.getById(run.id) ?? run;
      final liveRunContext = runContext ?? context;
      final checkpoint = WorkflowContext.fromJson(
        latest.contextJson['data'] is Map ? latest.contextJson : liveRunContext.toJson(),
      )..mergeSystemVariables(liveRunContext.systemVariables);
      if (runContext == null) checkpoint.merge(skipped);
      final updated = latest.copyWith(
        currentStepIndex: checkpointStepIndex ?? stepIndex + 1,
        contextJson: {...latest.contextJson, ...checkpoint.toJson(), ...skipped},
        updatedAt: DateTime.now(),
      );
      await _writeCheckpoint(updated);
      return updated;
    });
  }

  // ── Shared helpers ──────────────────────────────────────────────────────────

  Future<void> _persistRunAndContext(WorkflowRun run) => _checkpointLock.withLock(() => _writeCheckpoint(run));

  Future<void> _writeCheckpoint(WorkflowRun run) async {
    final snapshot = WorkflowContext.fromJson(run.contextJson);
    await _repository.updateOwned(run);
    await _persistContext(run.id, snapshot);
  }

  Future<void> _createWorkflowTaskTriple({
    required String taskId,
    required WorkflowRun run,
    required WorkflowStep step,
    required int stepIndex,
    required String title,
    required String description,
    required String? provider,
    required String? projectId,
    required int? maxTokens,
    required Map<String, dynamic> taskConfig,
  }) => workflow_task_factory.createWorkflowTaskTriple(
    ctx: _executionContext,
    workflowWorkspaceDir: _resolveWorkflowWorkspaceDir(),
    taskId: taskId,
    run: run,
    step: step,
    stepIndex: stepIndex,
    title: title,
    description: description,
    provider: provider,
    projectId: projectId,
    maxTokens: maxTokens,
    taskConfig: taskConfig,
  );

  /// Builds configJson for a task from a workflow step and its resolved config.
  Map<String, dynamic> _buildStepConfig(
    WorkflowRun run,
    WorkflowDefinition definition,
    WorkflowStep step,
    EffectiveStepConfig effective,
    WorkflowContext context, {
    required String resolvedWorktreeMode,
    required String effectivePromotion,
    Map<String, OutputConfig>? effectiveOutputs,
  }) => workflow_task_factory.buildStepConfig(
    run,
    definition,
    step,
    effective,
    context,
    resolvedWorktreeMode: resolvedWorktreeMode,
    effectivePromotion: effectivePromotion,
    workflowWorkspaceDir: _resolveWorkflowWorkspaceDir(),
    providerConfig: _skillPreflightConfig,
    effectiveOutputs: effectiveOutputs,
  );

  String _resolvedWorktreeModeForScope(
    WorkflowDefinition definition,
    WorkflowStep step,
    WorkflowContext context, {
    int? enclosingMaxParallel,
    bool enclosingMapScope = false,
  }) => step_config_policy.resolveWorktreeModeForScope(
    definition,
    step,
    context,
    roleDefaults: _roleDefaults,
    enclosingMaxParallel: enclosingMaxParallel,
    enclosingMapScope: enclosingMapScope,
    templateEngine: _templateEngine,
  );

  String _effectivePromotion(WorkflowGitStrategy? strategy, {required String resolvedWorktreeMode}) =>
      step_config_policy.effectivePromotion(strategy, resolvedWorktreeMode: resolvedWorktreeMode);

  bool _isLastBranchTouchingStepInScope(
    WorkflowDefinition definition,
    WorkflowStep step,
    Iterable<WorkflowStep> followingScopeSteps,
  ) {
    if (!_stepTouchesProjectBranch(definition, step)) return false;
    final currentRootId = _continueSessionRootStepId(definition, step);
    for (final candidate in followingScopeSteps) {
      if (!_stepTouchesProjectBranch(definition, candidate)) continue;
      if (_continueSessionRootStepId(definition, candidate) == currentRootId) {
        return false;
      }
    }
    return true;
  }

  bool _shouldBindWorkflowProject(
    WorkflowDefinition definition,
    WorkflowStep step,
    ResolvedStepConfig resolved, {
    Map<String, OutputConfig>? effectiveOutputs,
  }) => step_config_policy.shouldBindWorkflowProject(definition, step, resolved, effectiveOutputs: effectiveOutputs);

  bool _stepTouchesProjectBranch(WorkflowDefinition definition, WorkflowStep step) {
    return step_config_policy.stepTouchesProjectBranch(definition, step, roleDefaults: _roleDefaults);
  }

  String _continueSessionRootStepId(WorkflowDefinition definition, WorkflowStep step) =>
      continuedSessionRootStep(definition, step)?.id ?? step.id;

  /// Validates `story_specs` outputs emitted by the plan step.
  ///
  /// The primary side effect is path normalization against the emitted plan
  /// directory. When the step claims story-spec files that do not exist on
  /// disk, this returns a typed [StepValidationFailure] instead of mutating the
  /// output map with a reserved sentinel key.
  StorySpecOutputValidation _validateStorySpecOutputs(
    WorkflowRun run,
    WorkflowStep step,
    Map<String, dynamic> outputs,
    String? activeWorkspaceRoot,
  ) {
    final explicitPlanPath = (outputs['plan'] as String?)?.trim();
    final planPath = explicitPlanPath == null || explicitPlanPath.isEmpty ? null : explicitPlanPath;
    final planDir = (planPath == null || planPath.isEmpty) ? '' : p.dirname(planPath);

    final validation = step_outcome_normalizer.validateStorySpecOutputs(
      outputs,
      planDir: planDir,
      activeWorkspaceRoot: activeWorkspaceRoot,
    );
    final validationFailure = validation.validationFailure;
    if (validationFailure != null) {
      WorkflowExecutor._log.severe("Workflow '${run.id}': step '${step.id}': ${validationFailure.reason}");
    }
    return validation;
  }

  Future<String?> _resolveActiveWorkspaceRoot(
    WorkflowRun run,
    WorkflowDefinition definition,
    WorkflowContext context,
  ) async {
    final runWorktreePath = run.workflowWorktree?.path.trim();
    if (runWorktreePath != null && runWorktreePath.isNotEmpty) return runWorktreePath;

    final persistedWorktreePath = (await _repository.getWorktreeBinding(run.id))?.path.trim();
    if (persistedWorktreePath != null && persistedWorktreePath.isNotEmpty) return persistedWorktreePath;

    return _resolveProjectCheckoutRoot(definition, context);
  }

  /// The directory a bash step runs in by default: the one an agent step at the
  /// same position would use – the run's shared worktree, the foreach item's
  /// worktree, or the project checkout (inline, and per-task, where every agent
  /// task gets a fresh worktree of its own). Null when the run has no project
  /// workspace: the definition names no `project:` (agent steps then run outside
  /// any project too), or its project resolves to no checkout.
  ///
  /// A worktree whose directory is gone is created again through the host.
  ///
  /// Throws [StateError] when the step's scope uses a worktree that no earlier
  /// agent step has created yet: the runtime creates worktrees for agent tasks,
  /// and the engine cannot create one itself.
  Future<String?> _resolveBashWorkspaceRoot(
    WorkflowRun run,
    WorkflowDefinition definition,
    WorkflowStep step,
    WorkflowContext context, {
    MapContext? mapCtx,
    int? enclosingMaxParallel,
  }) async {
    if (definition.project == null) return null;
    final checkout = await _resolveProjectCheckoutRoot(definition, context);
    if (checkout == null) return null;
    final mode = _resolvedWorktreeModeForScope(
      definition,
      step,
      context,
      enclosingMaxParallel: enclosingMaxParallel,
      enclosingMapScope: mapCtx != null,
    );
    final (key, scope) = switch (mode) {
      'shared' => (WorkflowWorktreeBinding.keyFor(run.id), "the run's shared worktree"),
      'per-map-item' => (
        WorkflowWorktreeBinding.keyFor(run.id, mapIterationIndex: mapCtx?.index),
        mapCtx == null ? "the run's worktree" : "item ${mapCtx.index}'s worktree",
      ),
      _ => (null, null),
    };
    if (key == null) return checkout;
    final bindings = await _repository.getWorktreeBindings(run.id);
    final binding = bindings.where((binding) => binding.key == key).lastOrNull;
    final path = binding?.path.trim();
    if (binding == null || path == null || path.isEmpty) {
      throw StateError(
        "bash step '${step.id}' runs in $scope, which no earlier agent step has created; "
        'place an agent step before it in the same scope',
      );
    }
    final restore = _turnAdapter?.restoreWorktree;
    // The end of a failed run removes a worktree with nothing uncommitted in it, and a retry needs it again. The host is
    // asked even when the directory exists, because it may still be filling it for another step.
    if (restore != null) {
      return restore(
        projectId: _workflowProjectId(run, context) ?? '',
        binding: binding,
        baseRef: workflow_task_factory.workflowBaseRef(definition, context),
      );
    }
    return path;
  }

  /// The branch that holds [run]'s work: its integration branch, else the branch its shared worktree got for itself
  /// when `BRANCH` could not be checked out there, else the branch an inline run's checkout stands on, else `BRANCH`.
  /// Empty when there is none.
  Future<String> _workBranch(WorkflowRun run, WorkflowContext context) async {
    final integrationBranch = (context['_workflow.git.integration_branch'] as String?)?.trim() ?? '';
    if (integrationBranch.isNotEmpty) return integrationBranch;
    final branch = context.variables['BRANCH']?.trim() ?? '';
    if (isInlineWorkflowRun(run)) {
      // A definition that declares an inline worktree publishes `BRANCH`, so that is where its delivery is.
      if (WorkflowPublishChoice.of(context) == WorkflowPublishChoice.publish) return branch;
      final checkout = await _projectCheckoutRoot(_workflowProjectId(run, context));
      final git = _workflowGitPort;
      if (git == null || checkout == null) return branch;
      try {
        final current = await git.currentBranch(checkout, projectDir: checkout);
        return current == 'HEAD' ? '' : current;
      } catch (error, stackTrace) {
        // The run is ending: Git's trouble must not replace its own outcome.
        WorkflowExecutor._log.warning(
          "Workflow '${run.id}': could not read the branch of its checkout",
          error,
          stackTrace,
        );
        return '';
      }
    }
    final shared = (await _repository.getWorktreeBindings(run.id))
        .where((binding) => binding.key == WorkflowWorktreeBinding.keyFor(run.id))
        .lastOrNull
        ?.branch
        .trim();
    return shared != null && isWorkflowOwnedBranch(shared) ? shared : branch;
  }

  /// The project checkout of the run, or the default workspace root when the
  /// project resolves to none.
  Future<String?> _resolveProjectCheckoutRoot(WorkflowDefinition definition, WorkflowContext context) =>
      _projectCheckoutRoot(_templateEngine.resolveProjectId(definition.project, context));

  Future<String?> _projectCheckoutRoot(String? projectId) async {
    if (projectId == null) return _normalizedDefaultWorkspaceRoot();

    final localPath = (await _projectService?.get(projectId))?.localPath.trim();
    if (localPath != null && localPath.isNotEmpty) return localPath;

    final dataDirProjectPath = p.join(_dataDir, 'projects', projectId);
    return Directory(dataDirProjectPath).existsSync() ? dataDirProjectPath : _normalizedDefaultWorkspaceRoot();
  }

  /// The value of each [outputs] key declared with [OutputConfig.sourceWorktreeHead]: the commit [task]'s checkout
  /// points at, or empty, with a warning, when that commit is not what the step worked on or cannot be read.
  ///
  /// Call it before the step's promotion, which commits the pending changes this reports. Returns nothing for an inline
  /// run, whose steps judge the working tree rather than a commit.
  Future<Map<String, String>> _readWorktreeHeadOutputs(
    WorkflowRun run,
    WorkflowStep step,
    Task task,
    Map<String, OutputConfig>? outputs,
  ) async {
    final keys = [
      for (final MapEntry(:key, value: config) in (outputs ?? const <String, OutputConfig>{}).entries)
        if (config.source == OutputConfig.sourceWorktreeHead) key,
    ];
    if (keys.isEmpty || isInlineWorkflowRun(run)) return const {};

    final (:head, :problem) = await _committedCheckoutHead(task);
    if (problem != null) {
      WorkflowExecutor._log.warning(
        "Workflow '${run.id}': step '${step.id}' records no commit for ${keys.join(', ')}: $problem",
      );
    }
    return {for (final key in keys) key: head};
  }

  /// The full SHA [task]'s checkout points at, or an empty head and the problem that keeps it from being vouched for.
  Future<({String head, String? problem})> _committedCheckoutHead(Task task) async {
    final git = _workflowGitPort;
    if (git == null) return (head: '', problem: 'no Git access is configured');
    final worktreePath = (task.worktreeJson?['path'] as String?)?.trim() ?? '';
    final projectId = task.projectId?.trim() ?? '';
    try {
      // A task with neither runs in the agent workspace, so the default workspace root is not what it worked on.
      final projectDir = worktreePath.isEmpty && projectId.isEmpty ? null : await _projectCheckoutRoot(projectId);
      if (projectDir == null) return (head: '', problem: 'the step has no checkout to read');
      final checkout = worktreePath.isEmpty ? projectDir : worktreePath;

      // Status before HEAD: the other way round, a commit of pending changes between the two reads would report the
      // old revision as clean although the step worked on more than it.
      final status = await git.status(checkout, projectDir: projectDir);
      if (!status.indexClean || status.modified.isNotEmpty || status.untracked.isNotEmpty) {
        return (head: '', problem: 'its checkout held uncommitted changes');
      }
      return (head: await git.revParse(checkout, 'HEAD', projectDir: projectDir), problem: null);
    } catch (error) {
      // Broad on purpose: a host refuses a tampered worktree with its own exception type, and an unreadable revision
      // never fails the step.
      return (head: '', problem: '$error');
    }
  }

  String? _normalizedDefaultWorkspaceRoot() {
    final root = _defaultWorkspaceRoot?.trim();
    if (root == null || root.isEmpty) return null;
    return p.normalize(p.absolute(root));
  }

  bool _emitsStorySpecs(WorkflowDefinition definition) =>
      definition.steps.any((step) => step.outputs?.containsKey('story_specs') ?? false);

  bool _isPromotionAwareScope(
    WorkflowGitStrategy? strategy, {
    required String resolvedWorktreeMode,
    required bool hasCodingSteps,
  }) => step_config_policy.isPromotionAwareScope(
    strategy,
    resolvedWorktreeMode: resolvedWorktreeMode,
    hasCodingSteps: hasCodingSteps,
  );

  String? _mapItemSpecPath(MapContext mapCtx) {
    final item = mapCtx.item;
    final raw = switch (item) {
      final Map<String, dynamic> map => map['spec_path'],
      final Map<Object?, Object?> map => map['spec_path'],
      _ => null,
    };
    if (raw is! String) return null;
    final trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  String? _mapItemDisplayScope(MapContext mapCtx) {
    final item = mapCtx.item;
    final raw = switch (item) {
      final Map<String, dynamic> map => map['id'],
      final Map<Object?, Object?> map => map['id'],
      _ => null,
    };
    if (raw is! String) return null;
    final trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// Returns true if the workflow-level budget has been exceeded.
  ///
  /// [additionalTokens] is the evaluation-only foreach/loop-scope basis – see
  /// [workflow_budget_monitor.workflowBudgetExceeded].
  bool _workflowBudgetExceeded(WorkflowRun run, WorkflowDefinition definition, {int additionalTokens = 0}) =>
      workflow_budget_monitor.workflowBudgetExceeded(run, definition, additionalTokens: additionalTokens);

  Future<WorkflowRun?> _budgetPreflight(WorkflowRun run, WorkflowDefinition definition) async {
    var refreshedRun = await _repository.getById(run.id) ?? run;
    if (definition.maxTokens != null && !refreshedRun.tokenUsageComplete) {
      const msg =
          'Workflow accounting unavailable: token usage is incomplete; retry only after the settled task has complete matching usage.';
      _logRun(refreshedRun, msg, level: Level.INFO);
      await _failRun(refreshedRun, msg);
      return null;
    }
    refreshedRun = await _checkWorkflowBudgetWarning(refreshedRun, definition);
    if (!_workflowBudgetExceeded(refreshedRun, definition)) return refreshedRun;

    final msg = 'Workflow budget exceeded: ${refreshedRun.totalTokens} / ${definition.maxTokens} tokens';
    _logRun(refreshedRun, msg, level: Level.INFO);
    await _failRun(refreshedRun, msg);
    return null;
  }

  Future<WorkflowRun?> _reconcilePendingAccounting(
    WorkflowRun run,
    WorkflowContext context,
    WorkflowDefinition definition,
  ) async {
    // Older group checkpoints saved only one receipt, so they cannot prove which siblings settled.
    final scope = run.contextJson['_accounting.pendingScope'];
    if (scope == 'foreach' || scope == 'parallel') {
      await _failRun(
        run,
        'Workflow accounting unavailable: incompatible $scope checkpoint. '
        'Retry with the version that created the run before upgrading.',
      );
      return null;
    }
    final pending = run.contextJson[_pendingForeach] as List?;
    final cursor = run.executionCursor;
    final receipts =
        pending ??
        [
          {
            'taskId': run.contextJson['_accounting.pendingTaskId'],
            'stepId': run.contextJson['_accounting.pendingStepId'],
            'known': run.contextJson['_accounting.pendingKnownTokens'],
          },
        ];
    var additional = 0;
    var complete = run.contextJson['_accounting.baseComplete'] as bool? ?? run.tokenUsageComplete;
    void restoreSuccess(WorkflowContext target, String key, Task task) {
      target['$key.status'] = task.status.name;
      target.remove('$key.error');
      target.remove('step.$key.outcome.reason');
    }

    for (final row in receipts.cast<Map<String, dynamic>>()) {
      final taskId = row['taskId'] as String;
      final stepId = row['stepId'] as String;
      final task = await _taskService.get(taskId);
      if (task == null) {
        await _failRun(run, "Workflow accounting unavailable: settled task '$taskId' cannot be read.");
        return null;
      }
      final usage = await _readStepTokenCount(task);
      if (usage.readError) {
        await _failRun(
          run,
          "Workflow accounting unavailable: session usage for settled task '$taskId' cannot be read.",
        );
        return null;
      }
      additional += usage.knownTokens;
      complete = complete && usage.complete;
      final tokens = usage.complete ? (row['known'] as int) + usage.knownTokens : null;
      if (pending == null) {
        context['$stepId.tokenCount'] = tokens;
        if (tokens != null && context['step.$stepId.outcome'] == 'succeeded') restoreSuccess(context, stepId, task);
        continue;
      }
      if (tokens == null) continue;
      final controllerId = cursor!.nodeId;
      final index = row['index'] as int;
      final child = '$stepId[$index]';
      final loopBase = _nestedLoopKeyBase(stepId, controllerId, index);
      context.remove('$controllerId.tokenCount');
      if (context['$loopBase.tokens'] is int) {
        // The loop cursor already points to the interrupted body step or past a settled one.
        context['$loopBase.tokens'] = tokens;
        // The exit gate reads the body step, whose charge excludes earlier steps and rounds.
        final bodyId = row['bodyStepId'] as String;
        final snapshot = WorkflowContext(data: context['$loopBase.iterData'] as Map<String, dynamic>);
        snapshot['$bodyId.tokenCount'] = (row['bodyKnown'] as int) + usage.knownTokens;
        if (row['succeeded'] == true) restoreSuccess(snapshot, bodyId, task);
        context['$loopBase.iterData'] = snapshot.data;
        context.remove('$child.tokenCount');
      } else {
        context['$child.tokenCount'] = tokens;
        if (row['succeeded'] == true) {
          restoreSuccess(context, child, task);
          final completed = _completedForeachSubStepIds(context, controllerId, index)..add(stepId);
          _writeCompletedForeachSubStepIds(context, controllerId, index, completed);
        }
      }
    }
    var nextCursor = cursor;
    if (pending != null) {
      // A restart before the join must also charge settled siblings and prior attempts before the budget check.
      final controller = definition.steps[cursor!.stepIndex];
      final scope = workflow_budget_monitor.foreachScopeConsumedTokens(
        context.data,
        foreachStepId: controller.id,
        childStepIds: controller.foreachSteps!,
      );
      final committed = run.contextJson['_accounting.foreachCommittedTokens'] as int? ?? 0;
      if (scope > committed + additional) additional = scope - committed;
      // A permanent gap in a different sibling still blocks the run.
      complete = complete && !_hasIncompleteForeachUsage(context);
      nextCursor = WorkflowExecutionCursor.foreach(
        stepId: cursor.nodeId,
        stepIndex: cursor.stepIndex,
        totalItems: cursor.totalItems!,
        completedIndices: cursor.completedIndices,
        failedIndices: cursor.failedIndices,
        cancelledIndices: cursor.cancelledIndices,
        resultSlots: cursor.resultSlots,
        completedSubStepIdsByIndex: _completedForeachSubStepsByIndex(context, cursor.nodeId),
      );
    }
    final contextJson = {
      for (final entry in run.contextJson.entries)
        if (!entry.key.startsWith('_accounting.pending') && entry.key != '_accounting.baseComplete')
          entry.key: entry.value,
      ...context.toJson(),
    };
    if (pending != null) {
      contextJson['_accounting.foreachCommittedTokens'] =
          (run.contextJson['_accounting.foreachCommittedTokens'] as int? ?? 0) + additional;
    }
    final updated = run.copyWith(
      totalTokens: run.totalTokens + additional,
      tokenUsageComplete: complete,
      executionCursor: nextCursor,
      contextJson: contextJson,
      updatedAt: DateTime.now(),
    );
    await _persistRunAndContext(updated);
    return updated;
  }

  void _fireStepOutcome(
    WorkflowRun run,
    StepOutcome result, {
    required int stepIndex,
    required int totalSteps,
    String? displayScope,
    String? reason,
  }) => _fireStepCompletedEvent(
    run: run,
    step: result.step,
    stepIndex: stepIndex,
    totalSteps: totalSteps,
    taskId: result.task?.id ?? '',
    success: result.success,
    outcome: result.outcome,
    reason: reason ?? result.outcomeReason ?? result.error,
    tokenCount: result.tokenCount,
    tokenUsageComplete: result.tokenUsageComplete,
    displayScope: displayScope,
  );

  void _fireStepCompletedEvent({
    required WorkflowRun run,
    required WorkflowStep step,
    required int stepIndex,
    required int totalSteps,
    required String taskId,
    required bool success,
    required int tokenCount,
    bool tokenUsageComplete = true,
    String? outcome,
    String? reason,
    String? displayScope,
  }) {
    _eventBus.fire(
      WorkflowStepCompletedEvent(
        runId: run.id,
        stepId: step.id,
        stepName: step.name,
        stepIndex: stepIndex,
        totalSteps: totalSteps,
        taskId: taskId,
        success: success,
        outcome: outcome,
        reason: reason,
        tokenCount: tokenUsageComplete ? tokenCount : null,
        timestamp: DateTime.now(),
        displayScope: displayScope,
      ),
    );
  }

  void _fireRunStatusChangedEvent({
    required WorkflowRun run,
    required WorkflowRunStatus newStatus,
    String? errorMessage,
  }) {
    _eventBus.fire(
      WorkflowRunStatusChangedEvent(
        runId: run.id,
        definitionName: run.definitionName,
        oldStatus: run.status,
        newStatus: newStatus,
        errorMessage: errorMessage,
        timestamp: DateTime.now(),
      ),
    );
  }

  /// Returns the workflow workspace directory used for task behavior injection.
  ///
  /// Custom workflow workspaces are supplied by the turn adapter. When no
  /// custom workspace is configured, materializes the built-in workflow
  /// workspace under `<dataDir>/workflow-workspace`. A custom
  /// `workflow.workspace_dir` is operator-owned and left completely untouched.
  String _resolveWorkflowWorkspaceDir() {
    final cached = _workflowWorkspaceDirCache;
    if (cached != null) return cached;

    final defaultDir = p.join(_dataDir, 'workflow-workspace');
    final configuredDir = _turnAdapter?.workflowWorkspaceDir?.trim();
    final resolvedDir = (configuredDir == null || configuredDir.isEmpty) ? defaultDir : configuredDir;

    if (resolvedDir == defaultDir) {
      _reconcileManagedWorkflowAgentsMd(resolvedDir);
    }

    _workflowWorkspaceDirCache = resolvedDir;
    return resolvedDir;
  }

  /// Reconciles the default-path workflow-workspace `AGENTS.md` against the
  /// sibling `.dartclaw-managed.json` marker recording the content DartClaw
  /// last materialized.
  ///
  /// - absent file → write the built-in template + marker;
  /// - live file equals the marker → refresh to the current template only when
  ///   it changed (no-op otherwise);
  /// - live file differs from the marker → user edit, preserved untouched;
  /// - file present with no marker → one-time reconcile to the current template
  ///   + marker (matches the pre-marker self-heal behavior at the upgrade
  ///   boundary, after which edits are preserved).
  void _reconcileManagedWorkflowAgentsMd(String workspaceDir) {
    Directory(workspaceDir).createSync(recursive: true);
    final file = File(p.join(workspaceDir, 'AGENTS.md'));
    final marker = _workflowAgentsManagedMarkerFile(workspaceDir);

    if (!file.existsSync()) {
      _writeManagedWorkflowAgentsMd(file, marker);
      return;
    }

    final recorded = _readManagedWorkflowAgentsContent(marker);
    if (recorded == null) {
      // Pre-marker install: reconcile once, then respect later edits.
      _writeManagedWorkflowAgentsMd(file, marker);
      return;
    }

    final live = file.readAsStringSync();
    if (live != recorded) return; // User edit – preserve.
    if (recorded == builtInWorkflowAgentsMd) return; // Up to date – no-op.

    _writeManagedWorkflowAgentsMd(file, marker);
  }

  void _writeManagedWorkflowAgentsMd(File file, File marker) {
    // Marker before file: if the file write fails after the marker lands, the
    // next run never sees marker-absent, so it cannot clobber a user edit via
    // the pre-marker branch – it takes the preserve branch instead.
    marker.writeAsStringSync(
      jsonEncode({
        'managedContent': builtInWorkflowAgentsMd,
        'note':
            'Managed by DartClaw; edits are preserved once changed. '
            'Override the default via workflow.workspace_dir.',
      }),
    );
    file.writeAsStringSync(builtInWorkflowAgentsMd);
  }

  String? _readManagedWorkflowAgentsContent(File marker) {
    if (!marker.existsSync()) return null;
    try {
      final decoded = jsonDecode(marker.readAsStringSync());
      if (decoded is Map<String, dynamic> && decoded['managedContent'] is String) {
        return decoded['managedContent'] as String;
      }
    } catch (error, stackTrace) {
      WorkflowExecutor._log.warning(
        'Failed to read workflow-workspace managed marker ${marker.path}',
        error,
        stackTrace,
      );
    }
    return null;
  }

  File _workflowAgentsManagedMarkerFile(String workspaceDir) =>
      File(p.join(workspaceDir, 'AGENTS.md.dartclaw-managed.json'));

  /// Fires a warning event when the workflow reaches 80% of its token budget.
  ///
  /// Deduplicated via `_budget.warningFired` in [run.contextJson] – fires once per run.
  /// Returns updated [run] if the flag was set, otherwise returns [run] unchanged.
  /// [additionalTokens] widens the comparison basis only; the persisted run keeps
  /// its real total.
  Future<WorkflowRun> _checkWorkflowBudgetWarning(
    WorkflowRun run,
    WorkflowDefinition definition, {
    int additionalTokens = 0,
  }) => workflow_budget_monitor.checkWorkflowBudgetWarning(
    run: run,
    definition: definition,
    eventBus: _eventBus,
    repository: _repository,
    additionalTokens: additionalTokens,
  );

  /// Reads the step's cumulative token count from session KV or task metadata.
  ///
  /// For [continueSession] steps, subtracts the baseline stored in
  /// [Task.configJson]['_sessionBaselineTokens'] so workflow totals only reflect
  /// new turns, not the full shared-session history.
  Future<workflow_budget_monitor.WorkflowTokenUsage> _readStepTokenCount(Task task) =>
      workflow_budget_monitor.readStepTokenCount(task, _kvService, _workflowStepExecutionRepository);

  /// Reads the raw cumulative token total for [sessionId] from KV store.
  Future<int?> _readSessionTokens(String sessionId) => workflow_budget_monitor.readSessionTokens(_kvService, sessionId);

  void dispose() {
    approval_step_runner.cancelApprovalTimers(_approvalTimers);
  }
}
