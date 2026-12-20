part of 'server.dart';

// ---- Dependency-group structs -----------------------------------------------
//
// These are intentionally not exported from the package barrel — they are the
// composition surface between a composer in this package and DartclawServer.
// Every member outside ServerCoreDeps' three required services is optional, so
// a composer names only what its deployment actually has.

class ServerCoreDeps {
  final SessionService sessions;
  final MessageService messages;
  final AgentHarness worker;
  final String? dataDir;
  final String? staticDir;
  final AssetSource assetSource;
  final bool authEnabled;
  final String? gatewayToken;
  final RuntimeConfig? runtimeConfig;
  final KvService? kvService;
  final ConfigWriter? configWriter;
  final DartclawConfig? config;
  final ConfigNotifier? configNotifier;
  final RestartService? restartService;
  final HealthService? healthService;
  final TokenService? tokenService;
  final SessionResetService? resetService;
  final MessageRedactor? redactor;
  final GuardChain? guardChain;

  /// Audit sink for the MCP dispatch seam's one entry per `tools/call`.
  ///
  /// Read at [DartclawServer.fromDeps]: `registerTool` refuses registration
  /// after the handler starts, so the sink must exist at construction.
  final GuardAuditLogger? auditLogger;

  /// Registered tool name to canonical tool, for scoping a caller's view.
  final Map<String, CanonicalTool> mcpToolCanonicals;

  /// Bearers minted for the host harnesses, resolved by the `/mcp` route.
  final HarnessMcpBearers? mcpHarnessBearers;
  final String? webhookSecret;

  final ResultTrimmer? resultTrimmer;
  final Map<String, EffectiveContextCapabilities> effectiveContextCapabilities;

  /// Live model catalogues; read per render, never a startup snapshot.
  final ModelCatalogueLookup modelCatalogues;
  final LogicalAgentSessionService? logicalAgentSessions;
  final TemporaryConversationCapability? temporaryConversationCapability;

  const new({
    required this.sessions,
    required this.messages,
    required this.worker,
    this.dataDir,
    this.staticDir,
    this.assetSource = AssetSource.sourceTreeDefault,
    this.authEnabled = true,
    this.gatewayToken,
    this.runtimeConfig,
    this.kvService,
    this.configWriter,
    this.config,
    this.configNotifier,
    this.restartService,
    this.healthService,
    this.tokenService,
    this.resetService,
    this.redactor,
    this.guardChain,
    this.auditLogger,
    this.mcpToolCanonicals = const {},
    this.mcpHarnessBearers,
    this.webhookSecret,
    this.resultTrimmer,
    this.effectiveContextCapabilities = const {},
    this.modelCatalogues = noModelCatalogues,
    this.logicalAgentSessions,
    this.temporaryConversationCapability,
  });
}

class ServerTurnDeps {
  final ExecutionCoordinator? executions;
  final TurnManager turns;

  const new({required this.turns, this.executions});
}

class ServerChannelDeps {
  final ChannelManager? channelManager;
  final WhatsAppChannel? whatsAppChannel;
  final SignalChannel? signalChannel;
  final SlackChannel? slackChannel;
  final GoogleChatWebhookHandler? googleChatWebhookHandler;
  final GoogleChatSpaceEventsWiring? spaceEventsWiring;
  final ThreadBindingStore? threadBindingStore;

  const new({
    this.channelManager,
    this.whatsAppChannel,
    this.signalChannel,
    this.slackChannel,
    this.googleChatWebhookHandler,
    this.spaceEventsWiring,
    this.threadBindingStore,
  });
}

class ServerTaskDeps {
  final ProjectService? projectService;
  final GoalService? goalService;
  final TaskService? taskService;
  final TaskReviewService? taskReviewService;
  final WorktreeManager? worktreeManager;
  final TaskFileGuard? taskFileGuard;
  final RunnerObserver? runnerObserver;
  final MergeExecutor? mergeExecutor;
  final String? mergeStrategy;
  final String? baseRef;
  final TurnTraceService? traceService;
  final ReviewFeedbackRepository? reviewFeedbackRepository;
  final PromptJobRunRepository? promptJobRuns;

  /// The run metrics report; set only where review feedback is stored.
  final RunMetricsQuery? runMetrics;

  /// The improvement inbox; set only where proposals are stored.
  final ImprovementInbox? improvementInbox;
  final TaskEventService? taskEventService;
  final TaskEventRecorder? taskEventRecorder;
  final TaskProgressTracker? progressTracker;
  final Future<void> Function()? executionDrainer;

  /// [taskEventRecorder] and [progressTracker] are derived from
  /// [taskEventService], [taskService] and [eventBus] when the composer does
  /// not supply its own. [eventBus] is read for that derivation only — the
  /// server's own bus is the one in [ServerObservabilityDeps].
  new({
    this.projectService,
    this.goalService,
    TaskService? taskService,
    this.taskReviewService,
    this.worktreeManager,
    this.taskFileGuard,
    this.runnerObserver,
    this.mergeExecutor,
    this.mergeStrategy,
    this.baseRef,
    this.traceService,
    this.reviewFeedbackRepository,
    this.promptJobRuns,
    this.runMetrics,
    this.improvementInbox,
    TaskEventService? taskEventService,
    TaskEventRecorder? taskEventRecorder,
    TaskProgressTracker? progressTracker,
    this.executionDrainer,
    EventBus? eventBus,
  }) : taskService = taskService,
       taskEventService = taskEventService,
       taskEventRecorder =
           taskEventRecorder ??
           (taskEventService != null ? TaskEventRecorder(eventService: taskEventService, eventBus: eventBus) : null),
       progressTracker =
           progressTracker ??
           ((taskEventService != null && taskService != null && eventBus != null)
               ? TaskProgressTracker(eventBus: eventBus, tasks: taskService)
               : null);
}

class ServerObservabilityDeps {
  final EventBus? eventBus;
  final SseBroadcast? sseBroadcast;
  final ProviderStatusService? providerStatus;
  final MemoryFileService? memoryFile;
  final MemoryStatusService? memoryStatusService;
  final MemoryAdminService? memoryAdminService;
  final MemoryInspectionQuery? inspectMemorySearch;
  final ConversationSearchService? conversationSearch;
  final MemoryPruner? memoryPruner;
  final FullTextIndex? memoryIndex;
  final SearchBackend? searchBackend;
  final MemoryCorpusService? memoryCorpus;
  final ScheduleService? scheduleService;

  /// Loads a written `scheduling.jobs` list into [scheduleService].
  ///
  /// Handed to every surface that writes through `ScheduleMutationService`, so
  /// the tool, the jobs API and the scheduling page all report a job the
  /// scheduler holds rather than one waiting for a restart.
  final Future<void> Function()? schedulingJobsApplier;

  /// Parked `schedule_upsert` writes the scheduling page settles.
  final PendingScheduleChangeStore? pendingScheduleChanges;
  final WorkspaceGitSync? gitSync;
  final EventBusSseBridge? eventBusSseBridge;

  /// [eventBusSseBridge] is derived from [eventBus] and [sseBroadcast] when the
  /// composer does not supply its own.
  new({
    EventBus? eventBus,
    SseBroadcast? sseBroadcast,
    this.providerStatus,
    this.memoryFile,
    this.memoryStatusService,
    this.memoryAdminService,
    this.inspectMemorySearch,
    this.conversationSearch,
    this.memoryPruner,
    this.memoryIndex,
    this.searchBackend,
    this.memoryCorpus,
    this.scheduleService,
    this.schedulingJobsApplier,
    this.pendingScheduleChanges,
    this.gitSync,
    EventBusSseBridge? eventBusSseBridge,
  }) : eventBus = eventBus,
       sseBroadcast = sseBroadcast,
       eventBusSseBridge =
           eventBusSseBridge ??
           ((eventBus != null && sseBroadcast != null)
               ? EventBusSseBridge(bus: eventBus, broadcast: sseBroadcast)
               : null);
}

class ServerWebDeps {
  final WorkflowService? workflowService;

  /// The authority behind the run page's resume and cancel routes; they are not mounted without it.
  final WorkflowRunControl? workflowRunControl;
  final WorkflowDefinitionSource? workflowDefinitionSource;
  final TemporalKnowledgeGraphService? kgService;
  final KnowledgeReadAuthority? Function()? knowledgeReadAuthorityGetter;

  /// The provider the content classifier runs on; null while the guard is disabled.
  final String? contentGuardProvider;

  /// The model the content classifier uses; null while the guard is disabled.
  final String? contentGuardModel;
  final bool contentGuardFailOpen;
  final List<Map<String, dynamic>> schedulingJobs;
  final List<String> systemJobNames;
  final ConversationInboxService? inboxService;
  final ProductConversationSearchService? conversationSearch;
  final HumanCommandCatalog? commandCatalog;
  final SessionFindings? sessionFindings;

  const new({
    this.workflowService,
    this.workflowRunControl,
    this.workflowDefinitionSource,
    this.kgService,
    this.knowledgeReadAuthorityGetter,
    this.contentGuardProvider,
    this.contentGuardModel,
    this.contentGuardFailOpen = false,
    this.schedulingJobs = const [],
    this.systemJobNames = const [],
    this.inboxService,
    this.conversationSearch,
    this.commandCatalog,
    this.sessionFindings,
  });
}

// ---- Helpers exposed for the composition root -------------------------------

SidebarFeatureVisibility computeServerSidebarVisibility({
  required DartclawConfig? config,
  required bool hasChannels,
  required bool hasTaskService,
  required bool hasMemoryReviews,
  required List<Map<String, dynamic>> schedulingJobs,
}) => computeSidebarFeatureVisibility(
  config: config,
  hasChannels: hasChannels,
  hasTaskService: hasTaskService,
  hasMemoryReviews: hasMemoryReviews,
  schedulingJobs: schedulingJobs,
);

/// Registers system dashboard pages on the given server's page registry.
///
/// Called by `composeServer` after constructing the server so the
/// post-construction side-effects happen in one place.
void registerServerSystemPages(
  DartclawServer server, {
  required HealthService? healthService,
  required AgentHarness worker,
  required WhatsAppChannel? whatsAppChannel,
  required SignalChannel? signalChannel,
  required GoogleChatWebhookHandler? googleChatWebhookHandler,
  required GuardChain? guardChain,
  required ProviderStatusService? providerStatus,
  required ConfigWriter? configWriter,
  required WorkflowService? workflowService,
  required ProjectService? projectService,
  required PromptJobRunRepository? promptJobRuns,
  required ImprovementInbox? improvementInbox,
  required DartclawConfig? config,
  required SidebarFeatureVisibility visibility,
}) {
  registerSystemDashboardPages(
    server._pageRegistry,
    healthService: healthService,
    workerStateGetter: () => worker.state,
    whatsAppChannel: whatsAppChannel,
    signalChannel: signalChannel,
    googleChatChannel: googleChatWebhookHandler?.channel,
    guardChain: guardChain,
    providerStatus: providerStatus,
    runtimeConfigGetter: () => server._core.runtimeConfig,
    configWriter: configWriter,
    memoryStatusServiceGetter: () => server._observability.memoryStatusService,
    memoryAdminServiceGetter: () => server._observability.memoryAdminService,
    memoryPruneServiceGetter: () => server._memoryPruneService,
    memoryIndexGetter: () => server._observability.memoryIndex,
    searchBackendGetter: () => server._observability.searchBackend,
    memoryCorpusGetter: () => server._observability.memoryCorpus,
    scheduleServiceGetter: () => server._observability.scheduleService,
    schedulingJobsApplier: server._observability.schedulingJobsApplier,
    pendingScheduleChanges: server._observability.pendingScheduleChanges,
    kgServiceGetter: () => server._web.kgService,
    knowledgeReadAuthorityGetter: server._web.knowledgeReadAuthorityGetter,
    config: config,
    auditReader: server._core.dataDir != null ? AuditLogReader(dataDir: server._core.dataDir!) : null,
    settingsSurface: buildSettingsSurface(
      writer: configWriter,
      runtimeConfig: server._core.runtimeConfig,
      dataDir: server._core.dataDir,
      eventBus: server._observability.eventBus,
      configNotifier: server._core.configNotifier,
    ),
    channelAccessService: server._channelAccessService,
    guardEditorService: server._guardEditorService,
    pubsubHealthGetter: healthService != null
        ? () => healthService.pubsubHealth ?? const {'status': 'disabled', 'enabled': false}
        : null,
    showMemory: visibility.showMemory,
    showScheduling: visibility.showScheduling,
    showTasks: visibility.showTasks,
    hasTaskService: server._tasks.taskService != null,
    showWorkflows: workflowService != null,
    projectService: projectService,
    promptJobRuns: promptJobRuns,
    runMetrics: server._tasks.runMetrics,
    improvementInbox: improvementInbox,
  );
}

// ---- Logger -----------------------------------------------------------------

/// Redacts bearer secrets carried in query strings from request log lines.
///
/// Shelf's `logRequests()` logs the full URI including the query string. The
/// redacted parameters are the WhatsApp webhook `secret`, the gateway `token`
/// (`?token=` bootstrap URL the startup banner prints) and the signed
/// knowledge-source link `t`. Output goes through the standard [Logger] so it
/// gets colorized level/name and structured formatting.
final _httpLog = Logger('HTTP');
final _secretQueryParameter = RegExp(r'([?&])(secret|token|t)=[^&\s]*');

void _sanitizedLogger(String msg, bool isError) {
  final sanitized = msg.replaceAllMapped(_secretQueryParameter, (m) => '${m[1]}${m[2]}=REDACTED');
  if (isError) {
    _httpLog.severe(sanitized);
  } else {
    _httpLog.info(sanitized);
  }
}

final _localhostOrigin = RegExp(r'^http://(localhost|127\.0\.0\.1)(:\d+)?$');

Middleware _corsMiddleware() {
  return (Handler inner) => (Request request) async {
    final origin = request.headers['origin'] ?? '';
    final allowed = _localhostOrigin.hasMatch(origin);
    final corsOrigin = allowed ? origin : 'http://localhost';

    if (request.method == 'OPTIONS') {
      return Response.ok(
        '',
        headers: {
          'Access-Control-Allow-Origin': corsOrigin,
          'Access-Control-Allow-Methods': 'GET, POST, PATCH, DELETE, OPTIONS',
          'Access-Control-Allow-Headers': 'Content-Type, Authorization',
        },
      );
    }
    final response = await inner(request);
    return response.change(headers: {'Access-Control-Allow-Origin': corsOrigin});
  };
}
