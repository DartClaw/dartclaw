part of 'task_executor.dart';

extension _TaskExecutorHelpers on TaskExecutor {
  Future<bool> _admitQueuedTask(
    Task task, {
    required bool isWorkflow,
    required String provider,
    required ExecutionPolicy policy,
    required ({String? artifactsDir, Map<String, String>? spawnEnvironment})? workflowInputs,
  }) async {
    final runId = isWorkflow && !_workflowOnly ? task.workflowRunId : null;
    final admission = runId == null ? null : (_workflowAdmissions[task.id] = Completer<void>());
    try {
      if (runId != null) {
        // Register before reading the hold so pause either observes this admission
        // or the queue recheck observes its cancellation.
        final run = await _workflowRunRepository?.getById(runId);
        if ((run != null && (run.status != WorkflowRunStatus.running || run.executionStopPending)) ||
            (await _tasks.get(task.id))?.status != TaskStatus.queued ||
            _taskContainerStopProof?.call(task.id) != null) {
          return false;
        }
      }
      await _tasks.requireExecutionAuthority(task);
      final stopState = runId == null ? null : _workflowStops.putIfAbsent(runId, _WorkflowRunStopState.new);
      if (isWorkflow) WorkflowOneShotRunner.createArtifactsDirectory(task);
      final lease = await _executions.acquire(
        ExecutionRequest(
          surface: isWorkflow ? ExecutionSurface.workflow : ExecutionSurface.task,
          providerId: provider,
          policy: policy,
          sessionId: task.sessionId!,
          admission: ExecutionAdmission.failFast,
          taskId: task.id,
          allowedTools: _allowedTools(task),
          artifactsDir: workflowInputs?.artifactsDir,
          spawnEnvironment: workflowInputs?.spawnEnvironment,
          onWorkerTeardown: stopState == null
              ? null
              : (runner, quarantined) {
                  final stopConfirmed = switch (runner.harness) {
                    _ when runner.executionPolicy.isContainer => _taskContainerStopProof != null || !quarantined,
                    HarnessProcessContainment(ownsAllExecutionProcesses: true) => !quarantined,
                    _ => false,
                  };
                  if (!stopConfirmed) stopState.uncontainedTaskId ??= task.id;
                },
        ),
      );
      if (lease == null) return false;
      _providerUnavailableTaskIds.remove(task.id);
      Task? runningTask;
      try {
        runningTask = await _checkout(task);
      } finally {
        if (runningTask == null) await _releaseWorkflowLease(lease, stopState);
      }
      if (runningTask == null) return false;
      _trackExecutionTask(_runLeasedTask(runningTask, lease, stopState));
      return true;
    } finally {
      if (admission != null) {
        _workflowAdmissions.remove(task.id);
        admission.complete();
      }
    }
  }

  void _trackExecutionTask(Future<void> task) {
    _activeExecutionTasks.add(task);
    unawaited(
      task.whenComplete(() {
        _activeExecutionTasks.remove(task);
      }),
    );
  }

  Future<void> _runLeasedTask(Task runningTask, ExecutionLease lease, _WorkflowRunStopState? stopState) async {
    final runner = lease.runner;
    final stepTurns = _isWorkflowOrchestrated(runningTask) ? StepTurnRunner(runner) : null;
    final execution = _TaskExecution(runner, runningTask.sessionId!, stepTurns);
    _activeTaskExecutions[runningTask.id] = execution;
    try {
      final runId = runningTask.workflowRunId;
      if (!_workflowOnly && runId != null && _workflowRunRepository != null) {
        final run = await _workflowRunRepository.getById(runId);
        if (run?.executionStopPending == true || (await _tasks.get(runningTask.id))?.status != TaskStatus.running) {
          return;
        }
      }
      await _executeWithRunner(runningTask, execution, runnerIndex: lease.runnerId);
    } finally {
      try {
        await _releaseWorkflowLease(lease, stopState);
      } finally {
        execution.released.complete();
        _activeTaskExecutions.remove(runningTask.id);
      }
    }
  }

  Future<void> _releaseWorkflowLease(ExecutionLease lease, _WorkflowRunStopState? stopState) async {
    try {
      await lease.release();
    } catch (_) {
      if (stopState != null) stopState.uncontainedTaskId ??= lease.request.taskId!;
      rethrow;
    }
  }

  Future<Task?> _checkout(Task task) async {
    if (task.status == TaskStatus.running) {
      return await _tasks.claimRevision(task) ? task : null;
    }
    try {
      final running = await _tasks.transition(task.id, TaskStatus.running, expectedVersion: task.version);
      return running.copyWith(workflowStepExecution: task.workflowStepExecution);
    } on StateError {
      return null;
    } on VersionConflictException {
      return null;
    }
  }

  Future<Task> _hydrateWorkflowStepExecution(Task task) async {
    if (task.workflowStepExecution != null) return task;

    final repository = _workflowStepExecutionRepository;
    if (repository == null) return task;

    final execution = await repository.getByTaskId(task.id);
    if (execution == null) return task;

    return task.copyWith(workflowStepExecution: execution);
  }

  Future<Task?> _prepareExecutionSession(Task task) async {
    final continueSessionId = TaskConfigView(task, log: TaskExecutor._log).continueSessionId;
    final Session session;
    if (continueSessionId != null) {
      final existing = await _sessions.getSession(continueSessionId);
      if (existing == null || existing.type == SessionType.archive) {
        await _failureHandler.markFailedOrRetry(
          task,
          errorSummary:
              'continueSession: session "$continueSessionId" not found or archived. '
              'Ensure the preceding step completed successfully before this step runs.',
          kind: TaskFailureReason.sessionMissing,
          retryable: false,
        );
        return null;
      }
      session = existing;
    } else {
      session = await _sessions.getOrCreateByKey(SessionKey.taskSession(taskId: task.id), type: SessionType.task);
    }
    if (task.sessionId == session.id) return task;
    final updated = await _tasks.updateFields(task.id, sessionId: session.id);
    return updated.copyWith(workflowStepExecution: task.workflowStepExecution);
  }

  Future<_QueuedTaskDisposition> _prepareQueuedTask(Task task) async {
    final projectService = _projectService;
    if (projectService == null) return _QueuedTaskDisposition.ready;

    final projectId = taskProjectId(task);
    if (projectId == null) return _QueuedTaskDisposition.ready;

    final project = await projectService.get(projectId);
    if (project == null) {
      await _failForProject(task, projectId);
      return _QueuedTaskDisposition.handled;
    }
    if (project.status == ProjectStatus.cloning) return _QueuedTaskDisposition.waiting;
    if (project.status == ProjectStatus.error) {
      final detail = project.errorMessage?.trim();
      final summary = (detail == null || detail.isEmpty)
          ? 'Project "${project.name}" failed to clone'
          : 'Project "${project.name}" failed to clone: $detail';
      await _failureHandler.markFailedOrRetry(
        task,
        errorSummary: summary,
        kind: TaskFailureReason.projectSetup,
        retryable: false,
      );
      return _QueuedTaskDisposition.handled;
    }
    return _QueuedTaskDisposition.ready;
  }

  Future<void> _executeWithRunner(Task runningTask, _TaskExecution execution, {required int runnerIndex}) {
    final runner = execution.runner;
    return _executeCore(
      runningTask,
      stepTurns: execution.stepTurns,
      runnerIndex: runnerIndex,
      provider: runner.providerId,
      runnerPolicy: runner.executionPolicy,
      reserveTurn:
          (
            sessionId, {
            String? directory,
            String? model,
            String? effort,
            String? taskId,
            BehaviorFileService? behaviorOverride,
            required List<String>? allowedTools,
            required bool readOnly,
            PromptScope? promptScope,
            TurnProvenance? provenance,
          }) => runner.reserveAdmittedTurn(
            sessionId,
            agentName: 'task',
            directory: directory,
            model: model,
            effort: effort,
            taskId: taskId,
            behaviorOverride: behaviorOverride,
            allowedTools: allowedTools,
            readOnly: readOnly,
            promptScope: promptScope,
            provenance: provenance,
          ),
      executeTurn: runner.executeTurn,
      waitForOutcome: runner.waitForOutcome,
      waitForExecutionSettled: runner.waitForExecutionSettled,
    );
  }

  String _composePendingMessage(
    Task task, {
    required ExecutionPolicy? runnerPolicy,
    required TaskExecutionSite executionSite,
    String? workingDirectory,
  }) {
    final pushBackComment = TaskConfigView(task, log: TaskExecutor._log).pushBackComment;
    if (pushBackComment != null) {
      return _pushBackPrompt(pushBackComment, workingDirectory: workingDirectory);
    }

    return _initialPrompt(
      task,
      runnerPolicy: runnerPolicy,
      executionSite: executionSite,
      workingDirectory: workingDirectory,
    );
  }

  String _initialPrompt(
    Task task, {
    required ExecutionPolicy? runnerPolicy,
    required TaskExecutionSite executionSite,
    String? workingDirectory,
  }) {
    final buffer = StringBuffer();
    if (task.retryCount > 0) {
      final lastError = TaskConfigView(task, log: TaskExecutor._log).lastError;
      buffer
        ..writeln('## Retry Context')
        ..writeln()
        ..writeln('Previous attempt failed: ${lastError ?? "unknown error"}')
        ..writeln('This is retry ${task.retryCount} of ${task.maxRetries}.')
        ..writeln('Approach the task differently — avoid the strategy that caused the previous failure.')
        ..writeln();
    }

    buffer
      ..writeln('## Task: ${task.title}')
      ..writeln()
      ..writeln(task.description.trim());

    if (workingDirectory != null && workingDirectory.trim().isNotEmpty) {
      buffer
        ..writeln()
        ..writeln('### Working Directory')
        ..writeln('`$workingDirectory`')
        ..writeln()
        ..writeln('Use this directory as the only workspace for this task.');
    }

    if (runnerPolicy?.containerProfile == 'workspace') {
      buffer
        ..writeln()
        ..writeln('### Container Toolchains')
        ..writeln(
          'This workspace container has no direct network access. Language toolchains exist only when the '
          'configured `container.image` provides them; DartClaw\'s default image provides none.',
        )
        ..writeln(
          'Package registries are the exception: where DartClaw mirrors an ecosystem\'s registry, that package '
          'manager\'s registry variables (such as `PUB_HOSTED_URL` or `npm_config_registry`) already point at the '
          'read-only mirror. Each task starts in a new container with an empty package cache, so run the project\'s '
          'normal dependency install (for example `dart pub get` or `npm ci`) before you build or test, even when '
          'the checkout already holds resolved package files. Never resolve dependencies offline.',
        )
        ..writeln(
          'If a build or test command\'s binary is missing, report the missing binary by name in your final reply '
          'and point the operator to `docs/guide/security.md#language-toolchains-in-the-agent-image` '
          '(Language Toolchains in the Agent Image) and `container.image`. '
          'Stop work that requires the missing toolchain. Do not install or download a toolchain, '
          'replace it with another runtime, or run the commands on the host.',
        );
    }

    // A worktree's gitlink names a host path no container mounts, and host Git
    // owns every operation on it (host_worktree_git.dart).
    if ((runnerPolicy?.isContainer ?? false) && executionSite == TaskExecutionSite.worktree) {
      buffer
        ..writeln()
        ..writeln('### Git')
        ..writeln(
          'Git does not work inside this container: this checkout\'s repository stays on the host. '
          'Do not run `git` to read history, stage, commit, branch or push. '
          'DartClaw commits the files you change after you finish, and does any push or pull request itself. '
          'There is no diff to read: work out what changed from the files and from any spec, plan or report '
          'the task names.',
        );
    }

    final acceptanceCriteria = task.acceptanceCriteria?.trim();
    if (acceptanceCriteria != null && acceptanceCriteria.isNotEmpty) {
      buffer
        ..writeln()
        ..writeln('### Acceptance Criteria')
        ..writeln(acceptanceCriteria);
    }

    return buffer.toString().trimRight();
  }

  String _pushBackPrompt(String comment, {String? workingDirectory}) {
    final lines = <String>[
      '## Push-back Feedback',
      '',
      'The previous output was reviewed and pushed back with the following feedback:',
      '',
      comment,
    ];

    if (workingDirectory != null && workingDirectory.trim().isNotEmpty) {
      lines
        ..add('')
        ..add('### Working Directory')
        ..add('`$workingDirectory`')
        ..add('')
        ..add('Continue using `$workingDirectory` as the only workspace for this task.');
    }

    lines
      ..add('')
      ..add('Please address the feedback and try again.');
    return lines.join('\n');
  }

  Map<String, dynamic>? _clearPushBackComment(Map<String, dynamic> configJson) {
    if (!configJson.containsKey('pushBackComment')) return null;
    final next = Map<String, dynamic>.from(configJson)..remove('pushBackComment');
    return next;
  }

  List<String>? _allowedTools(Task task) => TaskConfigView(task, log: TaskExecutor._log).allowedTools;

  bool _isReadOnlyTask(Task task) => TaskConfigView(task, log: TaskExecutor._log).isReadOnly;

  bool _isWorkflowOrchestrated(Task task) => TaskConfigView(task, log: TaskExecutor._log).isWorkflowOrchestrated;

  /// Moves completed [task] to its post-completion status and runs the accept path where its own review mode or the
  /// deployment asks for one; the only place that decides so. A refused or failed accept leaves the task in review.
  ///
  /// A direct accept commits its `system` feedback row in the same transition, so a row that cannot be written leaves
  /// the task unaccepted.
  Future<void> _settleCompletion(Task task) async {
    final view = TaskConfigView(task, log: TaskExecutor._log);
    final postStatus = view.postCompletionStatus;
    final now = DateTime.now();
    await _tasks.transition(
      task.id,
      postStatus,
      now: now,
      trigger: 'system',
      feedback: postStatus == TaskStatus.accepted
          ? taskReviewFeedback(task, ReviewFeedbackResolution.accept, resolver: systemReviewResolver, at: now)
          : null,
    );
    final onAutoAccept = _onAutoAccept;
    if (onAutoAccept == null || postStatus != TaskStatus.review || view.isWorkflowOrchestrated) return;
    if (!_acceptOnCompletion && !view.autoAcceptsThroughReview) return;
    TaskExecutor._log.info('Auto-accepting completed task ${task.id} after review transition');
    try {
      await onAutoAccept(task.id);
    } catch (error, stackTrace) {
      TaskExecutor._log.warning('Auto-accept failed for task ${task.id}: $error', error, stackTrace);
    }
  }

  bool _taskNeedsWorktree(Task task) => TaskConfigView(task, log: TaskExecutor._log).needsWorktree;

  String? _modelOverride(Task task) => TaskConfigView(task, log: TaskExecutor._log).model;

  String? _effortOverride(Task task) => TaskConfigView(task, log: TaskExecutor._log).effort;

  int? _tokenBudget(Task task) => TaskConfigView(task, log: TaskExecutor._log).tokenBudget;

  String? _taskBaseRef(Task task) => TaskConfigView(task, log: TaskExecutor._log).baseRef;

  Future<String?> _resolveEffectiveBaseRef(Task task, Project project, {String? explicitBaseRef}) async {
    if (explicitBaseRef != null && explicitBaseRef.isNotEmpty) return explicitBaseRef;
    if (project.id == '_local' && _isWorkflowOrchestrated(task)) {
      final head = await _worktreeBinder.currentSymbolicHead(project.localPath, noSystemConfig: true);
      if (head != null && head.isNotEmpty) return head;
    }
    return project.defaultBranch;
  }

  String? _freshnessRefFor(Project project, String? baseRef) {
    if (baseRef == null || baseRef.isEmpty) return null;
    if (project.remoteUrl.isNotEmpty && baseRef.startsWith('origin/')) {
      final trimmed = baseRef.substring('origin/'.length).trim();
      return trimmed.isEmpty ? null : trimmed;
    }
    return baseRef;
  }

  Future<String?> _worktreeBaseRefFor(Task task, Project project, String? baseRef) async {
    if (baseRef == null || baseRef.isEmpty) return null;
    if (_isWorkflowOrchestrated(task) ||
        project.remoteUrl.isEmpty ||
        baseRef.startsWith('origin/') ||
        baseRef.startsWith('refs/')) {
      return baseRef;
    }
    return 'origin/$baseRef';
  }

  bool _isWorkflowOwnedLocalRef(String? ref) => ref != null && ref.startsWith('dartclaw/workflow/');

  /// [projectDir] is set when [executionDirectory] is a task worktree of it;
  /// [site] is which kind of directory [executionDirectory] is.
  Future<GitStatusSnapshot?> _captureReadOnlyProjectStatus(
    Task task,
    String executionDirectory, {
    required String? projectDir,
    required TaskExecutionSite site,
  }) async {
    if (!_isReadOnlyTask(task)) return null;
    // An agent-writable workspace is never a project repository: agents can
    // write its `.git/`, so host Git there would run their config and hooks.
    // The runtime directory is that workspace when there is no local repository.
    final agentWritable = switch (site) {
      TaskExecutionSite.agentWorkspace => true,
      TaskExecutionSite.runtimeDirectory => _localRepositoryDir == null,
      TaskExecutionSite.worktree || TaskExecutionSite.project => false,
    };
    if (agentWritable) {
      TaskExecutor._log.fine(
        'Task ${task.id}: skipping read-only mutation baseline in agent-writable "$executionDirectory"',
      );
      return null;
    }
    try {
      return await TaskReadOnlyGuard(
        worktreePath: executionDirectory,
        projectDir: projectDir,
        log: TaskExecutor._log,
      ).baseline();
    } on TamperedWorktreeException {
      rethrow;
    } catch (error) {
      TaskExecutor._log.fine(
        'Task ${task.id}: skipping read-only mutation baseline for "$executionDirectory" '
        'because git status threw: $error',
      );
      return null;
    }
  }

  Future<String?> _readOnlyMutationSummary(
    Task task,
    String executionDirectory,
    GitStatusSnapshot? baseline, {
    required String? projectDir,
  }) async {
    if (!_isReadOnlyTask(task) || baseline == null) return null;
    return TaskReadOnlyGuard(
      worktreePath: executionDirectory,
      projectDir: projectDir,
      log: TaskExecutor._log,
    ).mutationSummary(baseline);
  }

  String _defaultTurnFailureSummary(TurnStatus status) =>
      status == TurnStatus.cancelled ? 'Turn cancelled' : 'Turn execution failed';

  Future<void> _persistTrace(
    TurnTraceService traceService, {
    required TurnOutcome outcome,
    required String taskId,
    required int runnerId,
    String? model,
    String? provider,
  }) async {
    try {
      final endedAt = outcome.completedAt;
      final startedAt = endedAt.subtract(outcome.turnDuration);
      await traceService.insert(
        TurnTrace(
          id: TaskExecutor._uuid.v4(),
          sessionId: outcome.sessionId,
          taskId: taskId,
          runnerId: runnerId,
          model: model,
          provider: provider,
          startedAt: startedAt,
          endedAt: endedAt,
          inputTokens: outcome.inputTokens,
          outputTokens: outcome.outputTokens,
          cacheReadTokens: outcome.cacheReadTokens,
          cacheWriteTokens: outcome.cacheWriteTokens,
          isError: outcome.status != TurnStatus.completed,
          errorType: outcome.status != TurnStatus.completed ? outcome.errorMessage : null,
          toolCalls: outcome.toolCalls,
          toolCallCount: outcome.toolCallCount,
          failedToolCallCount: outcome.failedToolCallCount,
        ),
      );
    } catch (error, stackTrace) {
      TaskExecutor._log.warning('Failed to persist turn trace for task $taskId', error, stackTrace);
    }
  }
}
