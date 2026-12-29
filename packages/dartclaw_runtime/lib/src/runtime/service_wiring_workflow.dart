part of 'service_wiring.dart';

WorkflowTurnAdapter _buildWorkflowTurnAdapter(
  DartclawConfig config,
  _WiringContext ctx,
  StorageWiring storage,
  TaskWiring task,
  ProjectWiring project, {
  required String? localFallbackDir,
  required PrCreator? prCreator,
}) {
  final projectService = project.projectService;
  final pullRequests = prCreator ?? task.prCreator;

  Future<String> projectDirFor(String? projectId) =>
      _resolveWorkflowProjectDir(projectService, projectId, localFallbackDir: localFallbackDir);

  /// The project a run addresses, or `null` when it addresses none.
  ///
  /// Answers only — the caller decides what an unresolvable id means, because
  /// the arms disagree: terminal cleanup skips it, promotion reports it, and
  /// the rest refuse. A `null` here means either "no project id" (the
  /// zero-server lane falls back to its local repository) or "that id names no
  /// project", which is what `_local` is in a runtime with no local repository.
  Future<Project?> resolveProject(String? projectId) async {
    final trimmed = projectId?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      if (localFallbackDir != null) return null;
      return projectService.defaultProject;
    }
    if (localFallbackDir != null && trimmed == _localProjectId) return null;
    return projectService.get(trimmed);
  }

  /// The project [projectId] names, refusing rather than falling back — the
  /// shape every arm but terminal cleanup and promotion had before.
  Future<Project?> requireProject(String? projectId) async {
    final trimmed = projectId?.trim();
    final resolved = await resolveProject(projectId);
    if (resolved != null) return resolved;
    if (trimmed == null || trimmed.isEmpty) return null;
    if (trimmed == _localProjectId) {
      if (localFallbackDir != null) return null;
      throw ArgumentError(const NoLocalRepositoryException().message);
    }
    throw LaunchProjectNotFoundError(trimmed);
  }

  /// What the cleanup of [runId] covers, or null when [projectId] names no project.
  Future<({WorkflowGitCleanupPlan plan, List<Task> runTasks})?> cleanupOf(String runId, String projectId) async {
    final resolvedProject = await resolveProject(projectId);
    if (resolvedProject == null && !_isLocalProjectId(projectId)) return null;
    final runTasks = (await storage.taskService.list()).where((task) => task.workflowRunId == runId).toList();
    final projectDir = resolvedProject?.localPath ?? await projectDirFor(projectId);
    return (plan: buildWorkflowCleanupPlan(runId, runTasks, projectDir: projectDir), runTasks: runTasks);
  }

  return WorkflowTurnAdapter(
    workflowWorkspaceDir: config.workflow.workspaceDir ?? p.join(ctx.dataDir, 'workflow-workspace'),
    recordImprovementProposals: ImprovementWiring.of(storage).recorder(project, task, pullRequests, localFallbackDir),
    resolveStartContext: (definition, variables, {projectId, allowDirtyLocalPath = false, required mayPublish}) async {
      await ImprovementWiring.of(storage).startGuard.check(definition, variables, projectId: projectId);
      final declaresProject = definition.variables.containsKey('PROJECT');
      final declaresBranch = definition.variables.containsKey('BRANCH');

      // A run on the current checkout gets the `_local` id too: the engine's git lifecycle engages only for a run
      // that has a project.
      final effectiveProjectId = await resolveLaunchProjectId(
        projectService,
        projectId: projectId,
        variables: variables,
        inCurrentCheckout: localFallbackDir != null,
      );
      final resolvedProject = await requireProject(effectiveProjectId);

      String? effectiveBranch;
      if (declaresBranch) {
        final requestedBranch = variables['BRANCH']?.trim();
        if (requestedBranch != null && requestedBranch.isNotEmpty) {
          final safeRequestedBranch = _refVariable('BRANCH', requestedBranch);
          // A remote-backed project can name a ref this checkout has not
          // fetched yet, so `serve` skips the lookup for one. The zero-server
          // lane never does: it operates on one checkout that is the whole
          // truth about its refs, and that lookup is part of its git safety.
          if (localFallbackDir != null || resolvedProject == null || resolvedProject.remoteUrl.isEmpty) {
            final searchDir = resolvedProject?.localPath ?? await projectDirFor(effectiveProjectId);
            final exists = await workflowLocalRefExists(searchDir, safeRequestedBranch);
            if (!exists) {
              throw ArgumentError('Ref "$safeRequestedBranch" not found in project repository');
            }
          }
          effectiveBranch = safeRequestedBranch;
        } else if (resolvedProject != null) {
          effectiveBranch = await projectService.resolveWorkflowBaseRef(resolvedProject);
        } else {
          effectiveBranch = await _resolveSymbolicHeadBranch(await projectDirFor(effectiveProjectId)) ?? 'main';
        }
      }

      final localEndingAvailable = workflowProjectHasNoRemote(resolvedProject);
      final runMayPublish = mayPublish(localEndingAvailable: localEndingAvailable);

      if (runMayPublish && localEndingAvailable && (resolvedProject != null || localFallbackDir != null)) {
        await ensureWorkflowOrigin(resolvedProject?.localPath ?? await projectDirFor(effectiveProjectId));
      }

      // Both gates key off a resolved project: there is no project record to
      // check readiness or freshness against for a local-repository run.
      if (resolvedProject != null) {
        await ensureWorkflowProjectReady(
          project: resolvedProject,
          allowDirty: allowDirtyLocalPath,
          hasExplicitBranch: (variables['BRANCH']?.trim().isNotEmpty ?? false),
        );
        final refToValidate = _workflowFreshnessRefForProject(resolvedProject, effectiveBranch);
        await projectService.ensureFresh(resolvedProject, ref: refToValidate, strict: true);
      }

      // Only a publishing definition's `BASE_BRANCH` is a Pull-Request Base; any other's is its own (a diff base, say).
      // One that publishes without declaring it resolves its base at publish, but a missing base refuses it here.
      final declaresBase = definition.variables.containsKey('BASE_BRANCH');
      final pullRequestBase = runMayPublish
          ? await _resolvePullRequestBase(
              declaresBase ? variables['BASE_BRANCH'] : null,
              defaultBranch: () async => resolvedProject == null
                  ? config.tasks.worktreeBaseRef
                  : await _projectPullRequestBase(projectService, resolvedProject, takesBaseBranch: declaresBase),
            )
          : null;
      return WorkflowStartResolution(
        projectId: declaresProject ? effectiveProjectId : null,
        branch: declaresBranch ? effectiveBranch : null,
        pullRequestBase: declaresBase ? pullRequestBase : null,
        localEndingAvailable: localEndingAvailable,
      );
    },
    initializeWorkflowGit: ({required runId, required projectId, required baseRef, required perMapItem}) async {
      final resolvedProject = await requireProject(projectId);
      final effectiveBaseRef = resolvedProject != null
          ? await projectService.resolveWorkflowBaseRef(resolvedProject, requestedBranch: baseRef)
          : (baseRef.trim().isNotEmpty
                ? normalizeGitRefOperand(baseRef, label: 'workflow base ref')
                : (await _resolveSymbolicHeadBranch(await projectDirFor(projectId)) ?? 'main'));
      final integrationBranch = resolveIntegrationBranchName(runId, perMapItem: perMapItem);
      await ensureWorkflowLocalBranch(
        projectDir: resolvedProject?.localPath ?? await projectDirFor(projectId),
        branch: integrationBranch,
        baseRef: effectiveBaseRef,
        remoteBacked: workflowBranchFollowsRemote(
          localFallbackDir: localFallbackDir,
          projectRemoteUrl: resolvedProject?.remoteUrl ?? '',
        ),
      );
      return WorkflowGitIntegrationBranchResult(integrationBranch: integrationBranch);
    },
    promoteWorkflowBranch:
        ({
          required runId,
          required projectId,
          required branch,
          required integrationBranch,
          required strategy,
          String? storyId,
        }) async {
          final resolvedProject = await requireProject(projectId);
          if (resolvedProject == null && !_isLocalProjectId(projectId)) {
            return WorkflowGitPromotionError('Project "$projectId" not found');
          }
          final workflowRun = await storage.workflowRunRepository.getById(runId);
          return promoteWorkflowBranchLocally(
            projectDir: resolvedProject?.localPath ?? await projectDirFor(projectId),
            runId: runId,
            branch: branch,
            integrationBranch: integrationBranch,
            strategy: strategy,
            storyId: storyId,
            approvedCandidate: workflowApprovedCandidate(workflowRun?.contextJson ?? const {}),
          );
        },
    publishWorkflowBranch:
        ({
          required runId,
          required projectId,
          required branch,
          required pullRequestBase,
          required pushOnly,
          pullRequest,
        }) async {
          final workflowRun = await storage.workflowRunRepository.getById(runId);
          final resolvedProject = await resolveProject(projectId);
          // A zero-server run publishes what its own checkout can reach: locally
          // when there is no remote, otherwise a push against the project's
          // credentials. Both lanes open the pull request the project's strategy
          // asks for (ADR-066).
          if (localFallbackDir != null && resolvedProject == null) {
            return _publishWorkflowBranchWithoutProject(
              projectDir: await projectDirFor(projectId),
              taskService: storage.taskService,
              runId: runId,
              branch: branch,
              pullRequestBase: await _resolvePullRequestBase(
                pullRequestBase,
                defaultBranch: () async => config.tasks.worktreeBaseRef,
              ),
              handoff: pullRequest?.handoff,
              approvedCandidate: workflowApprovedCandidate(workflowRun?.contextJson ?? const {}),
            );
          }
          return publishWorkflowBranchWithProjectAuth(
            runId: runId,
            projectId: projectId,
            branch: branch,
            pullRequestBase: pullRequestBase,
            projectService: projectService,
            taskService: storage.taskService,
            remotePushService: task.remotePushService,
            prCreator: pullRequests,
            notes: workflowPublishNotes(workflowRun),
            approvedCandidate: workflowApprovedCandidate(workflowRun?.contextJson ?? const {}),
            pushOnly: pushOnly,
            pullRequest: pullRequest,
            refreshTrackingRef: localFallbackDir != null,
          );
        },
    landWorkflowBranch:
        ({required runId, required projectId, required branch, required baseRef, required moveBase}) async {
          final resolvedProject = await requireProject(projectId);
          return landWorkflowBranch(
            projectDir: resolvedProject?.localPath ?? await projectDirFor(projectId),
            branch: branch,
            baseRef: baseRef,
            moveBase: moveBase,
          );
        },
    restoreWorktree: ({required projectId, required binding, required baseRef}) async =>
        task.taskExecutor.restoreWorkflowWorktree(binding, project: await requireProject(projectId), baseRef: baseRef),
    uncommittedWorktrees: ({required runId, required projectId}) async =>
        await (await cleanupOf(runId, projectId))?.plan.uncommittedWorktrees() ?? const [],
    cleanupWorkflowGit: ({required runId, required projectId, required status, required preserveWorktrees}) async {
      if (preserveWorktrees) return;
      final cleanup = await cleanupOf(runId, projectId);
      if (cleanup == null) return;
      final deleteRemote = config.workflow.cleanup.deleteRemoteBranchOnFailure && status == 'failed';
      await _runWorkflowGitCleanupPlan(
        cleanup.plan,
        remoteBranchesToDelete: deleteRemote
            ? await workflowPushedBranches(storage.taskService, cleanup.runTasks)
            : const <String>{},
        run: await storage.workflowRunRepository.getById(runId),
        restoreFromKeptBranch: true,
      );
    },
    workflowBranchHoldsUndeliveredWork: ({required runId, required projectId, required branch}) async {
      final cleanup = await cleanupOf(runId, projectId);
      return cleanup != null &&
          await _workflowBranchHoldsUndeliveredWork(
            cleanup.plan,
            await storage.workflowRunRepository.getById(runId),
            branch,
          );
    },
    cleanupWorktreeForRetry: ({required projectId, required branch, required preAttemptSha}) async {
      final projectDir = await _projectDirOrNull(projectService, projectId, localFallbackDir);
      if (projectDir == null) return 'project "$projectId" not found';
      return cleanupWorktreeForRetry(projectDir: projectDir, branch: branch, preAttemptSha: preAttemptSha);
    },
    captureWorkflowBranchSha: ({required projectId, required branch}) async {
      final projectDir = await _projectDirOrNull(projectService, projectId, localFallbackDir);
      if (projectDir == null) return null;
      return captureWorkflowBranchSha(projectDir: projectDir, branch: branch);
    },
    captureAndCleanWorktreeForRetry: ({required projectId, required branch, preAttemptSha}) async {
      final projectDir = await _projectDirOrNull(projectService, projectId, localFallbackDir);
      if (projectDir == null) {
        return (sha: null, isDirty: false, cleanupError: 'project "$projectId" not found');
      }
      final result = await captureAndCleanWorktreeForRetry(
        projectDir: projectDir,
        branch: branch,
        preAttemptSha: preAttemptSha,
      );
      return (sha: result.sha, isDirty: result.isDirty, cleanupError: result.cleanupError);
    },
    runResolverAttemptUnderLock: <T>({required projectId, required body}) async {
      final projectDir = await _projectDirOrNull(projectService, projectId, localFallbackDir);
      if (projectDir == null) {
        throw ArgumentError('Project "$projectId" not found');
      }
      return runWorkflowGitResolverAttemptUnderLock<T>(projectDir: projectDir, body: body);
    },
    reserveTurn: (sessionId) => ctx._serverTurns.reserveTurn(sessionId, promptScope: PromptScope.task),
    reserveTurnWithWorkflowWorkspaceDir: (sessionId, workflowWorkspaceDir) => ctx._serverTurns.reserveTurn(
      sessionId,
      agentName: 'task',
      behaviorOverride: BehaviorFileService(
        workspaceDir: workflowWorkspaceDir,
        maxMemoryBytes: config.memory.maxBytes,
        onboardingExpiryDays: config.onboarding.expiryDays,
        compactInstructions: config.context.compactInstructions,
        identifierPreservation: config.context.identifierPreservation,
        identifierInstructions: config.context.identifierInstructions,
      ),
      promptScope: PromptScope.task,
    ),
    executeTurn: ctx._serverTurns.executeTurn,
    waitForOutcome: (sessionId, turnId) async {
      final outcome = await ctx._serverTurns.waitForOutcome(sessionId, turnId);
      return WorkflowTurnOutcome(status: outcome.status.name);
    },
    availableRunnerCount: () => ctx._serverTurns.availableRunnerCount,
  );
}

/// The checkout a retry/lock helper addresses, or `null` when the named project
/// does not exist and there is no local repository to stand in for it.
Future<String?> _projectDirOrNull(ProjectService projectService, String projectId, String? localFallbackDir) async {
  if (_isLocalProjectId(projectId)) return localFallbackDir;
  final resolved = await projectService.get(projectId);
  if (resolved != null) return resolved.localPath;
  // A lane with a local repository still refuses a *named* project it cannot
  // find; falling back there would run the retry against the wrong checkout.
  if (localFallbackDir != null) throw StateError('Project "$projectId" not found');
  return null;
}

/// The publish of a zero-server run that addresses no project: it only pushes, from its checkout.
Future<WorkflowGitPublishResult> _publishWorkflowBranchWithoutProject({
  required String projectDir,
  required TaskService taskService,
  required String runId,
  required String branch,
  required String pullRequestBase,
  required WorkflowPullRequestHandoff? handoff,
  required String? approvedCandidate,
}) async {
  final result = await publishWorkflowBranchLocally(
    projectDir: projectDir,
    branch: branch,
    pullRequestBase: pullRequestBase,
    approvedCandidate: approvedCandidate,
    handoff: handoff,
  );
  if (result.status == WorkflowPublishStatus.success) {
    await _recordWorkflowPublishArtifacts(taskService, runId: runId, branch: branch, result: result);
  }
  return result;
}

/// Pushes [branch] of a local-path [project] through its checkout's own `origin`.
///
/// Returns [project] with the push URL as its remote when that names a `github.com` repository, so the pull request
/// opens where the branch went (ADR-066). Otherwise [project] is returned as it is.
Future<(WorkflowGitPublishResult, Project)> _publishWorkflowBranchThroughCheckout(
  Project project, {
  required String branch,
  required String pullRequestBase,
  required String? approvedCandidate,
  required WorkflowPullRequestHandoff? handoff,
}) async {
  var published = project;
  final result = await publishWorkflowBranchLocally(
    projectDir: project.localPath,
    branch: branch,
    pullRequestBase: pullRequestBase,
    approvedCandidate: approvedCandidate,
    handoff: handoff,
    onPushed: (destination) {
      if (GitHubRepositoryRef.tryParse(destination) != null) published = project.copyWith(remoteUrl: destination);
    },
  );
  return (result, published);
}

Future<WorkflowGitPublishResult> _publishWorkflowBranchWithCredentials({
  required Project project,
  required RemotePushService pushService,
  required String branch,
  required String pullRequestBase,
  required String? approvedCandidate,
  required WorkflowPullRequestHandoff? handoff,
  Future<ProcessResult> Function()? fetchRemoteTrackingRef,
}) async {
  final String destination;
  try {
    destination = await pushService.workflowPushDestination(project);
  } catch (error) {
    return WorkflowGitPublishResult(
      status: WorkflowPublishStatus.failed,
      branch: branch,
      remote: 'origin',
      prUrl: '',
      error: 'Failed to resolve one push URL for origin.',
    );
  }
  return publishWorkflowBranchWithRemotePush(
    projectDir: project.localPath,
    branch: branch,
    pullRequestBase: pullRequestBase,
    approvedCandidate: approvedCandidate,
    handoff: handoff,
    destination: destination,
    pushBranch: (revision) =>
        pushService.push(project: project, branch: branch, sourceRevision: revision, expectedDestination: destination),
    fetchPullRequestBase: () => pushService.fetchTrackingRef(project: project, branch: pullRequestBase),
    fetchRemoteTrackingRef: fetchRemoteTrackingRef,
  );
}

/// Opens the pull request [project]'s strategy asks for once the push succeeded,
/// and records the publish artifacts. A [project] that has no remote, even
/// after its publish, has no repository to open one on.
///
/// Under `github-pr`, a run whose workflow hands off a [pullRequest] fails when
/// publish ends without a pull request URL, so the promised PR never vanishes
/// behind a successful push (ADR-066). [pushOnly] promises none and opens none.
Future<WorkflowGitPublishResult> _finishWorkflowPublish(
  WorkflowGitPublishResult pushResult, {
  required Project project,
  required String pullRequestBase,
  required TaskService taskService,
  required PrCreator prCreator,
  required String runId,
  required String? notes,
  required bool pushOnly,
  required WorkflowPullRequest? pullRequest,
}) async {
  final branch = pushResult.branch;
  if (pushResult.status != WorkflowPublishStatus.success) {
    return pushResult;
  }
  final opensPullRequest = !pushOnly && project.pr.strategy == PrStrategy.githubPr;
  var result = pushResult;
  if (opensPullRequest && !workflowProjectHasNoRemote(project)) {
    final artifactTask = await _latestWorkflowTask(taskService, runId);
    final prResult = await prCreator.create(
      project: project,
      task:
          artifactTask ??
          Task(
            id: 'workflow-$runId',
            title: 'workflow($runId)',
            description: 'Workflow publish from $branch',
            createdAt: DateTime.now(),
          ),
      branch: branch,
      base: pullRequestBase,
      notes: notes,
      pullRequest: pullRequest,
    );
    result = switch (prResult) {
      PrCreated(:final url, :final warnings) => WorkflowGitPublishResult(
        status: WorkflowPublishStatus.success,
        branch: pushResult.branch,
        remote: pushResult.remote,
        prUrl: url,
        warnings: warnings,
      ),
      PrCreationFailed(:final error, :final details) => WorkflowGitPublishResult(
        status: WorkflowPublishStatus.failed,
        branch: pushResult.branch,
        remote: pushResult.remote,
        prUrl: '',
        error: '$error: $details',
      ),
    };
  }
  if (opensPullRequest &&
      pullRequest != null &&
      result.status == WorkflowPublishStatus.success &&
      result.prUrl.isEmpty) {
    result = WorkflowGitPublishResult(
      status: WorkflowPublishStatus.failed,
      branch: result.branch,
      remote: result.remote,
      prUrl: '',
      error:
          'Project "${project.id}" has pr.strategy github-pr and the workflow hands off a pull request, but publish '
          'opened none; opening one needs the project\'s github.com remote and github-token credential. Branch '
          '"${result.branch}" was published.',
    );
  }
  await _recordWorkflowPublishArtifacts(taskService, runId: runId, branch: branch, result: result);
  return result;
}

Future<Task?> _latestWorkflowTask(TaskService taskService, String runId) async {
  final runTasks = (await taskService.list()).where((candidate) => candidate.workflowRunId == runId).toList()
    ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
  return runTasks.isEmpty ? null : runTasks.last;
}

/// Records the branch (and pull request, when one exists) as artifacts of the
/// run's last task — the one implementation both publish arms use.
Future<void> _recordWorkflowPublishArtifacts(
  TaskService taskService, {
  required String runId,
  required String branch,
  required WorkflowGitPublishResult result,
}) async {
  final artifactTask = await _latestWorkflowTask(taskService, runId);
  if (artifactTask == null) return;
  await _persistWorkflowArtifact(taskService, runId, artifactTask.id, 'Workflow Branch', ArtifactKind.branch, branch);
  if (result.prUrl.isNotEmpty) {
    await _persistWorkflowArtifact(
      taskService,
      runId,
      artifactTask.id,
      'Workflow Pull Request',
      ArtifactKind.pr,
      result.prUrl,
    );
  }
}

String? _workflowFreshnessRefForProject(Project project, String? branch) {
  if (branch == null || branch.isEmpty) return null;
  if (project.remoteUrl.isNotEmpty && branch.startsWith('origin/')) {
    final trimmed = branch.substring('origin/'.length).trim();
    return trimmed.isEmpty ? null : trimmed;
  }
  return branch;
}

Future<void> _persistWorkflowArtifact(
  TaskService taskService,
  String runId,
  String? taskId,
  String name,
  ArtifactKind kind,
  String content,
) async {
  if (taskId == null || taskId.isEmpty) return;
  await taskService.addArtifact(
    id: 'workflow-publish-$runId-${kind.name}-${DateTime.now().microsecondsSinceEpoch}',
    taskId: taskId,
    name: name,
    kind: kind,
    path: content,
  );
}

/// Derives the PR-body notes for a workflow publish: the run's blocked-outcome
/// summary, scrubbed line-by-line. The scrub is defense-in-depth at this
/// boundary – the summary embeds context reason strings and the PR body is an
/// off-machine sink (alongside the engine-side sanitization and PrCreator's
/// code-block framing). Null when the run row is missing or nothing blocked.
String? workflowPublishNotes(WorkflowRun? run) {
  if (run == null) return null;
  return workflowBlockedOutcomeSummary(run)?.split('\n').map(scrubAgentReportedText).join('\n');
}

/// The ref a run's [variable] names with [value].
///
/// Whoever starts the run supplies it, so a [value] that is no safe ref name throws an [ArgumentError] naming both,
/// which every start path reports as the caller's error.
String _refVariable(String variable, String value) {
  try {
    return normalizeGitRefOperand(value, label: 'workflow $variable');
  } on FormatException catch (error) {
    throw ArgumentError(error.message);
  }
}

/// The Pull-Request Base of a run: the branch [requested] names, else [defaultBranch], the project's own.
Future<String> _resolvePullRequestBase(String? requested, {required Future<String> Function() defaultBranch}) async =>
    requested == null || requested.trim().isEmpty ? await defaultBranch() : _refVariable('BASE_BRANCH', requested);

/// The configured default branch of [project]. A local-path project that configures none targets the one its `origin`
/// names: its checkout's current branch is where the work starts, so a finished plan branch would target itself.
///
/// [takesBaseBranch] says that the run can name its base with `BASE_BRANCH`.
Future<String> _projectPullRequestBase(
  ProjectService projectService,
  Project project, {
  bool takesBaseBranch = false,
}) async {
  if (!workflowProjectHasNoRemote(project) || project.defaultBranch.trim().isNotEmpty) {
    return projectService.resolveWorkflowBaseRef(project);
  }
  final (:branch, :problem) = await originDefaultBranch(project.localPath);
  if (branch != null) return branch;
  throw WorkflowStartPreconditionException(
    'No pull-request base for local-path project "${project.id}": its checkout records no default branch of origin, '
    'and $problem. ${takesBaseBranch ? 'Name the base with BASE_BRANCH, or record' : 'Record'} the default branch with '
    '`git remote set-head origin <branch>` after a `git fetch origin`.',
  );
}

/// Pushes [branch] and opens the pull request [projectId]'s strategy asks for, against [pullRequestBase] or, when that
/// is null, the project's own. [pushOnly] runs the same checks and push, and opens no pull request.
/// [refreshTrackingRef] also fetches the pushed branch's tracking ref into a remote-backed project's checkout.
Future<WorkflowGitPublishResult> publishWorkflowBranchWithProjectAuth({
  required String runId,
  required String projectId,
  required String branch,
  required String? pullRequestBase,
  required ProjectService projectService,
  required TaskService taskService,
  required RemotePushService remotePushService,
  required PrCreator prCreator,
  bool pushOnly = false,
  String? notes,
  WorkflowPullRequest? pullRequest,
  String? approvedCandidate,
  bool refreshTrackingRef = false,
}) async {
  final resolvedProject = await projectService.get(projectId);
  if (resolvedProject == null) {
    return WorkflowGitPublishResult(
      status: WorkflowPublishStatus.failed,
      branch: branch,
      remote: 'origin',
      prUrl: '',
      error: 'Project "$projectId" not found',
    );
  }

  final base = await _resolvePullRequestBase(
    pullRequestBase,
    defaultBranch: () => _projectPullRequestBase(projectService, resolvedProject),
  );
  final (result, published) = workflowProjectHasNoRemote(resolvedProject)
      ? await _publishWorkflowBranchThroughCheckout(
          resolvedProject,
          branch: branch,
          pullRequestBase: base,
          approvedCandidate: approvedCandidate,
          handoff: pullRequest?.handoff,
        )
      : (
          await _publishWorkflowBranchWithCredentials(
            project: resolvedProject,
            pushService: remotePushService,
            branch: branch,
            pullRequestBase: base,
            approvedCandidate: approvedCandidate,
            handoff: pullRequest?.handoff,
            fetchRemoteTrackingRef: refreshTrackingRef
                ? () => remotePushService.fetchTrackingRef(project: resolvedProject, branch: branch)
                : null,
          ),
          resolvedProject,
        );
  return _finishWorkflowPublish(
    result,
    project: published,
    pullRequestBase: base,
    taskService: taskService,
    prCreator: prCreator,
    runId: runId,
    notes: notes,
    pushOnly: pushOnly,
    pullRequest: pullRequest,
  );
}

const _legacySessionCostFreshInputKey = 'new_input_tokens';
final _serviceWiringLog = Logger('DartclawRuntime');

Future<void> _dropLegacySessionCostEntries(KvService kvService) async {
  final entries = await kvService.getByPrefix('session_cost:');
  var dropped = 0;
  for (final entry in entries.entries) {
    try {
      final decoded = jsonDecode(entry.value);
      if (decoded is Map<String, dynamic> && decoded.containsKey(_legacySessionCostFreshInputKey)) {
        await kvService.delete(entry.key);
        dropped++;
      }
    } catch (_) {
      continue; // Malformed or deleted key — skip silently; migration is best-effort.
    }
  }
  _serviceWiringLog.info('Dropped $dropped legacy session_cost entries (pre-Tier-1b schema)');
}
