part of 'service_wiring.dart';

/// Required execution services, each refusing with the composition that omitted it.
extension DartclawRuntimeExecutionStack on DartclawRuntime {
  ExecutionCoordinator get requireExecutions => executions ?? _absent('executions');
  SessionResetService get requireResetService => resetService ?? _absent('resetService');
  SelfImprovementService get requireSelfImprovement =>
      selfImprovement ??
      (throw StateError('DartclawRuntime.selfImprovement is composed only for the connected server runtime.'));

  Never _absent(String field) => throw StateError(
    'DartclawRuntime.$field is not composed in a lifecycle-only build '
    '(HeadlessRuntimeStaging.completeForLifecycle). Complete for execution instead.',
  );
}

DartclawRuntime _assembleRuntime(
  _WiringContext ctx,
  Future<ProviderProbeEnvironment> Function(String providerId) providerProbeEnvironment,
  DartclawServer? server,
  StorageWiring storage,
  HarnessWiring? harness,
  SchedulingWiring? scheduling,
  ChannelWiring? channel,
  SecurityWiring? security,
  TaskWiring task,
  ProjectWiring project,
  WorkflowRegistry workflowRegistry,
  WorkflowService workflowService,
  AlertRouter? alertRouter,
  ThreadBindingLifecycleManager? lifecycleManager,
  WorkflowRunNotificationSubscriber? runNotifications,
  ScopeReconciler? scopeReconciler,
  GroupSessionInitializer? groupSessionInit,
  OutboundMcpPool? outboundMcpPool, {
  required String? localRepositoryDir,
  Future<void> Function()? trackedWorkflowGitCleanup,
  StandaloneExecutionLease? standaloneExecutionLease,
}) {
  return DartclawRuntime(
    server: server,
    closeStorage: () async {
      try {
        await storage.closeBackends();
      } finally {
        await standaloneExecutionLease?.release();
      }
    },
    agentExecutionRepository: storage.agentExecutionRepository,
    taskService: storage.taskService,
    harness: harness?.harness,
    executions: harness?.executions,
    scheduleService: scheduling?.scheduleService,
    kvService: storage.kvService,
    resetService: harness?.resetService,
    selfImprovement: harness?.selfImprovement,
    channelManager: channel?.channelManager,
    authEnabled: harness?.authEnabled ?? false,
    containerIsolationActive: security?.containersEnabled ?? false,
    tokenService: server == null ? null : harness?.tokenService,
    eventBus: ctx.eventBus,
    containerAuthorities: security != null && security.containersEnabled ? security.acquireContainerAuthority : null,
    projectService: project.projectService,
    configNotifier: ctx.configNotifier,
    outboundMcpPool: outboundMcpPool,
    sessionService: storage.sessions,
    messageService: storage.messages,
    workflowStepExecutionRepository: storage.workflowStepExecutionRepository,
    worktreeManager: task.worktreeManager,
    localRepositoryDir: localRepositoryDir,
    taskExecutor: task.hasExecutionStack ? task.taskExecutor : null,
    workflowRegistry: workflowRegistry,
    workflowService: workflowService,
    standaloneLease: standaloneExecutionLease,
    providerProbeEnvironment: providerProbeEnvironment,
    contentScan: security?.contentScan,
    prepareExecutionShutdown: task.prepareExecutionShutdown,
    shutdownExtras: () async {
      try {
        await lifecycleManager?.dispose();
        // The zero-server lane owns the invocation repository for the life of
        // the process, so its worktrees and branches are swept here — after the
        // in-flight one-shots are cancelled and the executor has drained, and
        // before the subscribers and the run repository behind it go away.
        await task.prepareExecutionShutdown();
        await task.drainExecutions();
        await trackedWorkflowGitCleanup?.call();
        await task.dispose();
        // `DartclawServer.shutdown` disposes the coordinator on the server path;
        // a headless build has no server, so it is disposed here instead —
        // closing the capacity gates, draining leases and stopping any worker.
        if (server == null) await harness?.executions.dispose();
        await harness?.usageTracker.drain();
        await workflowService.dispose();
        await alertRouter?.cancel();
        await channel?.taskNotificationSubscriber?.dispose();
        await runNotifications?.dispose();
        await harness?.disposePrimaryContainer();
        await security?.dispose();
        groupSessionInit?.dispose();
        await scopeReconciler?.cancel();
        await storage.disposeTurnStateStore();
        await scheduling?.dispose();
        await project.dispose();
      } finally {
        try {
          await storage.personalMemoryCorpus?.close();
        } finally {
          await outboundMcpPool?.close();
        }
      }
    },
  );
}
