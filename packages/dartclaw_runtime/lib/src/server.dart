import 'dart:async';
import 'dart:convert';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager;
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart'
    show GoogleChatSpaceEventsWiring, GoogleChatWebhookHandler, googleChatSubscriptionRoutes;
import 'package:dartclaw_signal/dartclaw_signal.dart';
import 'package:dartclaw_slack/dartclaw_slack.dart';
import 'package:dartclaw_whatsapp/dartclaw_whatsapp.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowDefinitionSource, WorkflowService;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:shelf_static/shelf_static.dart';

import 'api/runner_routes.dart';
import 'api/channel_access_service.dart';
import 'api/config_api_routes.dart';
import 'api/workflow_routes.dart';
import 'api/config_routes.dart';
import 'api/guard_editor_service.dart';
import 'api/emergency_stop_routes.dart';
import 'api/event_bus_sse_bridge.dart';
import 'api/github_webhook.dart';
import 'api/goal_routes.dart';
import 'api/memory_routes.dart';
import 'api/search_inspection_routes.dart';
import 'api/project_routes.dart';
import 'api/provider_routes.dart';
import 'api/review_feedback_routes.dart';
import 'api/run_metrics_routes.dart';
import 'api/session_routes.dart';
import 'conversation/session_findings.dart';
import 'api/session_routes_support.dart' show ModelCatalogueLookup, noModelCatalogues;
import 'api/sse_broadcast.dart';
import 'api/task_routes.dart';
import 'api/task_sse_routes.dart';
import 'temporary_conversation_capability.dart';
import 'api/trace_routes.dart';
import 'api/webhook_routes.dart';
import 'audit/audit_log_reader.dart';
import 'execution_coordinator.dart';
import 'auth/auth_middleware.dart';
import 'auth/auth_rate_limiter.dart';
import 'auth/origin_host_guard.dart';
import 'auth/security_headers.dart';
import 'auth/token_service.dart';
import 'asset_resolver.dart';
import 'context/result_trimmer.dart';
import 'conversation/inbox_service.dart';
import 'conversation/conversation_service.dart';
import 'conversation/human_command_catalog.dart';
import 'conversation/product_conversation_search.dart';
import 'health/health_service.dart';
import 'generated/embedded_assets.g.dart';
import 'memory/memory_status_service.dart';
import 'memory/memory_prune_service.dart';
import 'memory/memory_admin_service.dart';
import 'mcp/harness_mcp_bearers.dart';
import 'mcp/mcp_router.dart';
import 'knowledge/knowledge_read_authority.dart';
import 'mcp/mcp_server.dart';
import 'improvement/improvement_inbox.dart' show ImprovementInbox;
import 'observability/run_metrics_query.dart';
import 'project/project_mutation_service.dart';
import 'provider_status_service.dart';
import 'restart_service.dart';
import 'runtime_config.dart';
import 'scheduling/pending_schedule_change.dart';
import 'scheduling/schedule_service.dart';
import 'session/session_reset_service.dart';
import 'task/runner_observer.dart';
import 'task/goal_service.dart';
import 'task/task_action_service.dart';
import 'task/merge_executor.dart';
import 'task/task_event_recorder.dart';
import 'task/task_creation_service.dart';
import 'task/task_progress_tracker.dart';
import 'task/task_file_guard.dart';
import 'task/task_review_service.dart';
import 'task/task_service.dart';
import 'task/workflow_run_control.dart';
import 'task/worktree_manager.dart';
import 'templates/error_page.dart';
import 'embedded_static_handler.dart';
import 'templates/sidebar.dart' show NavItem, SidebarData, buildSidebar;
import 'templates/topbar.dart' show pageTopbarTemplate;
import 'turn_manager.dart' show TurnManager;
import 'web/dashboard_page.dart';
import 'web/page_registry.dart';
import 'web/page_support.dart' show restartBannerHtml;
import 'web/sidebar_data_builder.dart';
import 'web/sidebar_feature_visibility.dart';
import 'web/signal_pairing_routes.dart';
import 'web/settings/settings_surface.dart';
import 'web/system_pages.dart';
import 'web/web_routes.dart';
import 'web/web_utils.dart';
import 'web/whatsapp_pairing_routes.dart';
import 'workspace/workspace_git_sync.dart';

part 'server_deps.dart';

/// Shelf-based HTTP server composing all DartClaw routes and middleware.
class DartclawServer {
  final ServerCoreDeps _core;
  final ServerTurnDeps _turn;
  final ServerChannelDeps _channels;
  final ServerTaskDeps _tasks;
  final ServerObservabilityDeps _observability;
  final ServerWebDeps _web;

  final McpProtocolHandler _mcpHandler;
  final PageRegistry _pageRegistry = PageRegistry();
  final AuthRateLimiter _authRateLimiter = AuthRateLimiter();
  Handler? _builtHandler;
  Handler? _requestHandler;
  bool _registrationLocked = false;
  ConversationService? _conversation;

  late final MemoryPruneService _memoryPruneService = MemoryPruneService(
    pruner: _observability.memoryPruner,
    kvService: _core.kvService,
  );
  late final TaskCreationService? _taskCreationService = _tasks.taskService == null
      ? null
      : TaskCreationService(tasks: _tasks.taskService!, projects: _tasks.projectService);
  late final TaskActionService? _taskActionService = _tasks.taskService == null
      ? null
      : TaskActionService(
          tasks: _tasks.taskService!,
          reviewService:
              _tasks.taskReviewService ??
              TaskReviewService(
                tasks: _tasks.taskService!,
                worktreeManager: _tasks.worktreeManager,
                taskFileGuard: _tasks.taskFileGuard,
                mergeExecutor: _tasks.mergeExecutor,
                projectService: _tasks.projectService,
                dataDir: _core.dataDir,
                mergeStrategy: _tasks.mergeStrategy ?? 'squash',
                baseRef: _tasks.baseRef ?? 'main',
              ),
          turns: _turn.turns,
          worktreeManager: _tasks.worktreeManager,
          taskFileGuard: _tasks.taskFileGuard,
          projectService: _tasks.projectService,
        );
  late final ChannelAccessService? _channelAccessService = _core.configWriter == null || _core.dataDir == null
      ? null
      : ChannelAccessService(
          writer: _core.configWriter!,
          dataDir: _core.dataDir!,
          whatsAppChannel: _channels.whatsAppChannel,
          signalChannel: _channels.signalChannel,
          googleChatChannel: _channels.googleChatWebhookHandler?.channel,
          slackChannel: _channels.slackChannel,
          channelManager: _channels.channelManager,
          eventBus: _observability.eventBus,
        );
  late final GuardEditorService? _guardEditorService = _core.configWriter == null || _core.dataDir == null
      ? null
      : GuardEditorService(
          writer: _core.configWriter!,
          dataDir: _core.dataDir!,
          configNotifier: _core.configNotifier,
          guardChain: _core.guardChain,
        );

  TurnManager get turns => _turn.turns;
  ProviderStatusService? get providerStatus => _observability.providerStatus;
  TaskEventService? get taskEventService => _tasks.taskEventService;
  TaskEventRecorder? get taskEventRecorder => _tasks.taskEventRecorder;
  String get _appName => _core.config?.server.name ?? 'DartClaw';

  /// Internal constructor — prefer `composeServer` to assemble instances.
  new fromDeps({
    required ServerCoreDeps core,
    required ServerTurnDeps turn,
    required ServerChannelDeps channels,
    required ServerTaskDeps tasks,
    required ServerObservabilityDeps observability,
    required ServerWebDeps web,
  }) : _core = core,
       _turn = turn,
       _channels = channels,
       _tasks = tasks,
       _observability = observability,
       _web = web,
       _mcpHandler = McpProtocolHandler(
         resultTrimmer: core.resultTrimmer,
         guardChain: _auditedGuardChain(core),
         auditLogger: core.auditLogger,
         toolCanonicals: core.mcpToolCanonicals,
       );

  /// Returns [ServerCoreDeps.guardChain], refusing it without an audit sink.
  ///
  /// The two fields are independent nullables, so a composer can otherwise get
  /// guard enforcement with no record - the one pairing `docs/guide/customization.md`
  /// rules out. A null sink makes the dispatch seam's audit a silent no-op, so
  /// nothing downstream would report the omission. Supplying neither stays
  /// legal: a host that guards nothing audits nothing.
  static GuardChain? _auditedGuardChain(ServerCoreDeps core) {
    if (core.guardChain != null && core.auditLogger == null) {
      throw ArgumentError.value(
        null,
        'auditLogger',
        'a guard chain requires an audit sink: guard enforcement with no audit trail is not a supported '
            'composition. Pass a GuardAuditLogger, or omit the guard chain.',
      );
    }
    return core.guardChain;
  }

  /// Register an MCP tool that will be exposed to agents via the MCP endpoint.
  ///
  /// Must be called before the server starts handling requests. Throws
  /// [StateError] if called after the first MCP request has been processed.
  ///
  /// Duplicate tool names are silently skipped (first registration wins) with
  /// a warning logged. Registered tools appear in the MCP `tools/list`
  /// response and are dispatched via `tools/call`.
  void registerTool(McpTool tool) => _mcpHandler.registerTool(tool);

  /// Register a routable dashboard page.
  ///
  /// Pages appear in sidebar navigation unless they implement [DashboardNavigationExclusion].
  ///
  /// Must be called before the server starts handling requests.
  void registerDashboardPage(DashboardPage page) {
    if (_registrationLocked) {
      throw StateError('Cannot register dashboard pages after the server has started handling requests');
    }
    _pageRegistry.register(page);
  }

  /// Register a guard that is appended after the existing guard chain.
  ///
  /// Must be called before the server starts handling requests.
  void registerGuard(Guard guard) {
    if (_registrationLocked) {
      throw StateError('Cannot register guards after the server has started handling requests');
    }

    final guardChain = _core.guardChain;
    if (guardChain == null) {
      throw StateError('Cannot register guards without a guard chain');
    }

    guardChain.addGuard(guard);
  }

  /// Register a channel with the configured [ChannelManager].
  ///
  /// This only adds the channel to the manager. It does not auto-connect the
  /// channel or add any extra routes.
  ///
  /// Must be called before the server starts handling requests.
  void registerChannel(Channel channel) {
    if (_registrationLocked) {
      throw StateError('Cannot register channels after the server has started handling requests');
    }

    final channelManager = _channels.channelManager;
    if (channelManager == null) {
      throw StateError('Cannot register channels without a channel manager');
    }

    channelManager.registerChannel(channel);
  }

  /// Subscribe to runtime events emitted by the configured [EventBus].
  ///
  /// Must be called before the server starts handling requests.
  StreamSubscription<T> onEvent<T extends DartclawEvent>(void Function(T event) callback) {
    if (_registrationLocked) {
      throw StateError('Cannot register event listeners after the server has started handling requests');
    }

    final eventBus = _observability.eventBus;
    if (eventBus == null) {
      throw StateError('Cannot register event listeners without an event bus');
    }

    return eventBus.on<T>().listen(callback);
  }

  /// The MCP protocol handler, exposed for testing.
  McpProtocolHandler get mcpHandler => _mcpHandler;

  Future<void> _seedAndStartProgressTracker(TaskProgressTracker tracker) async {
    final taskService = _tasks.taskService;
    final taskEventService = _tasks.taskEventService;
    if (taskService == null || taskEventService == null) return;
    try {
      final runningTasks = await taskService.list(status: TaskStatus.running);
      for (final task in runningTasks) {
        final tokenBudget =
            (task.configJson['tokenBudget'] as num?)?.toInt() ?? (task.configJson['budget'] as num?)?.toInt();
        final events = await taskEventService.listForTask(task.id);
        tracker.seedFromEvents(
          task.id,
          events.map((e) => {'kind': e.kind.name, 'details': Map<String, dynamic>.from(e.details)}).toList(),
          tokenBudget: tokenBudget,
        );
      }
    } catch (e) {
      // Non-critical — tracker still starts and processes new events.
    }
    tracker.start();
  }

  Future<void> shutdown() async {
    final mutationsDrained = _conversation?.beginShutdown();
    _tasks.progressTracker?.dispose();
    // Before awaiting the mutations: one of them may be parked on a lane that only cancelling a turn can free.
    _turn.turns.closeAdmission();
    for (final sessionId in _turn.turns.activeSessionIds.toList()) {
      await _turn.turns.cancelTurn(sessionId);
    }
    await mutationsDrained;
    await _conversation?.drain();
    await _tasks.executionDrainer?.call();
    await _channels.spaceEventsWiring?.dispose();
    await _web.inboxService?.dispose();
    await _observability.eventBusSseBridge?.cancel();
    await _observability.sseBroadcast?.dispose();
    await _channels.channelManager?.dispose();
    final executions = _turn.executions;
    if (executions != null) {
      await executions.dispose();
    } else {
      await _core.worker.dispose();
    }
    await _core.messages.dispose();
    await _observability.memoryFile?.dispose();
    await _core.configWriter?.dispose();
  }

  Handler get handler => _requestHandler ??= (Request request) {
    _builtHandler ??= _buildHandler();
    return _builtHandler!(request);
  };

  void _validateDependencies() {
    if (_tasks.taskService != null) {
      if (_tasks.worktreeManager == null) {
        throw StateError('taskService requires worktreeManager');
      }
      if (_tasks.taskFileGuard == null) {
        throw StateError('taskService requires taskFileGuard');
      }
      if (_tasks.mergeExecutor == null) {
        throw StateError('taskService requires mergeExecutor');
      }
      if (_tasks.runnerObserver == null) {
        throw StateError('taskService requires runnerObserver');
      }
    }

    if (_core.configWriter != null) {
      if (_core.restartService == null) {
        throw StateError('configWriter requires restartService');
      }
      if (_observability.sseBroadcast == null) {
        throw StateError('configWriter requires sseBroadcast');
      }
    }
  }

  Handler _buildHandler() {
    _validateDependencies();
    _registrationLocked = true;

    // Seed and start the progress tracker if available.
    final tracker = _tasks.progressTracker;
    if (tracker != null) {
      unawaited(_seedAndStartProgressTracker(tracker));
    }

    final router = Router();

    _mountHealthRoutes(router);
    _mountMcpRoutes(router);
    _mountStaticRoutes(router);
    _mountWebhookRoutes(router);
    _mountWhatsAppPairingRoutes(router);
    _mountSignalPairingRoutes(router);
    _mountConfigRoutes(router);
    _mountConfigApiRoutes(router);
    _mountProviderRoutes(router);
    _mountMemoryRoutes(router);
    _mountGoalRoutes(router);
    _mountProjectRoutes(router);
    _mountTaskRoutes(router);
    _mountEmergencyStopRoutes(router);
    _mountWorkflowRoutes(router);
    _mountGoogleChatSubscriptionRoutes(router);
    _mountRunnerRoutes(router);
    _mountSessionRoutes(router);
    _mountWebRoutes(router);

    return _buildPipeline(router);
  }

  void _mountHealthRoutes(Router router) {
    final hs = _core.healthService;
    if (hs != null) {
      router.get('/health', (Request request) async {
        final status = await hs.getStatus();
        return Response.ok(jsonEncode(status), headers: {'Content-Type': 'application/json'});
      });
    }
  }

  void _mountMcpRoutes(Router router) {
    final gatewayToken = _core.gatewayToken;
    final host = _core.config?.server.host;
    final unauthenticatedLoopback = !_core.authEnabled && host != null && isLoopbackHost(host);
    if (gatewayToken != null || unauthenticatedLoopback) {
      router.post(
        '/mcp',
        mcpRoute(
          _mcpHandler,
          gatewayToken: gatewayToken,
          requireLoopbackHost: unauthenticatedLoopback,
          clients: gatewayToken == null ? const [] : (_core.config?.gateway.mcpClients ?? const []),
          auditLogger: _core.auditLogger,
          harnessBearers: _core.mcpHarnessBearers,
          rateLimiter: _authRateLimiter,
          eventBus: _observability.eventBus,
          trustedProxies: _core.config?.auth.trustedProxies ?? const [],
        ),
      );
    }
  }

  void _mountStaticRoutes(Router router) {
    final handler = _core.assetSource == AssetSource.embedded
        ? createEmbeddedStaticHandler(embeddedServerAssets, embeddedServerBinaryAssets)
        : _filesystemStaticHandler();
    router.mount('/static/', createVersionedStaticHandler(handler));
  }

  Handler _filesystemStaticHandler() {
    final staticHandler = createStaticHandler(_core.staticDir!, defaultDocument: null);

    return (Request request) async {
      final response = await staticHandler(request);
      if (response.statusCode != 200) {
        return response;
      }

      final headers = Map<String, String>.from(response.headers);
      headers['Cache-Control'] = 'no-cache';
      return response.change(headers: headers);
    };
  }

  void _mountWebhookRoutes(Router router) {
    final githubWebhookHandler = _buildGitHubWebhookHandler();
    final webhookRouter = webhookRoutes(
      whatsApp: _channels.whatsAppChannel,
      webhookSecret: _core.webhookSecret,
      googleChat: _channels.googleChatWebhookHandler,
      github: githubWebhookHandler,
      slack: _channels.slackChannel,
      auditLogger: _core.auditLogger,
      eventBus: _observability.eventBus,
      trustedProxies: _core.config?.auth.trustedProxies ?? const [],
    );
    router.mount('/', webhookRouter.call);
  }

  GitHubWebhookHandler? _buildGitHubWebhookHandler() {
    final config = _core.config;
    final workflows = _web.workflowService;
    final definitions = _web.workflowDefinitionSource;
    if (config == null || workflows == null || definitions == null) {
      return null;
    }
    GitHubWebhookConfig? githubConfig;
    try {
      githubConfig = config.extension<GitHubWebhookConfig>('github');
    } catch (_) {
      githubConfig = null; // Extension absent or malformed — GitHub webhook disabled.
    }
    if (githubConfig == null || !githubConfig.enabled) {
      return null;
    }
    WebhookDeliveryStore? deliveryStore;
    final dataDir = _core.dataDir;
    if (dataDir != null) {
      deliveryStore = openWebhookDeliveryStore(p.join(dataDir, 'webhook_deliveries'));
    }
    return GitHubWebhookHandler(
      config: githubConfig,
      workflows: workflows,
      definitions: definitions,
      projects: _tasks.projectService,
      eventBus: _observability.eventBus,
      trustedProxies: config.auth.trustedProxies,
      deliveryStore: deliveryStore,
    );
  }

  void _mountWhatsAppPairingRoutes(Router router) {
    final waChannel = _channels.whatsAppChannel;
    if (waChannel != null) {
      final waRouter = whatsappPairingRoutes(
        whatsAppChannel: waChannel,
        sessions: _core.sessions,
        pageRegistry: _pageRegistry,
        tasksEnabled: _tasks.taskService != null && _observability.eventBus != null,
        appName: _appName,
      );
      router.mount('/whatsapp', waRouter.call);
    }
  }

  void _mountSignalPairingRoutes(Router router) {
    final sigChannel = _channels.signalChannel;
    if (sigChannel != null) {
      final sigRouter = signalPairingRoutes(
        signalChannel: sigChannel,
        sessions: _core.sessions,
        pageRegistry: _pageRegistry,
        tasksEnabled: _tasks.taskService != null && _observability.eventBus != null,
        appName: _appName,
      );
      router.mount('/signal', sigRouter.call);
    }
  }

  void _mountConfigRoutes(Router router) {
    final rc = _core.runtimeConfig;
    if (rc != null) {
      final cfgRouter = configRoutes(
        runtimeConfig: rc,
        scheduleService: _observability.scheduleService,
        gitSync: _observability.gitSync,
        heartbeatIntervalMinutes: _core.config?.scheduling.heartbeatIntervalMinutes ?? 30,
        scheduledJobs: _web.schedulingJobs,
      );
      router.mount('/', cfgRouter.call);
    }
  }

  void _mountConfigApiRoutes(Router router) {
    final cw = _core.configWriter;
    final cfg = _core.config;
    final rc = _core.runtimeConfig;
    final dd = _core.dataDir;
    if (cw != null && cfg != null && rc != null && dd != null) {
      final cfgApiRouter = configApiRoutes(
        config: cfg,
        writer: cw,
        validator: const ConfigValidator(),
        runtimeConfig: rc,
        dataDir: dd,
        restartService: _core.restartService,
        sseBroadcast: _observability.sseBroadcast,
        whatsAppChannel: _channels.whatsAppChannel,
        signalChannel: _channels.signalChannel,
        googleChatChannel: _channels.googleChatWebhookHandler?.channel,
        slackChannel: _channels.slackChannel,
        eventBus: _observability.eventBus,
        configNotifier: _core.configNotifier,
        guardChain: _core.guardChain,
        channelAccessService: _channelAccessService,
        guardEditorService: _guardEditorService,
        applyJobs: _observability.schedulingJobsApplier,
        reservedJobIds: () => _observability.scheduleService?.builtInJobIds ?? const {},
      );
      router.mount('/', cfgApiRouter.call);
    }
  }

  void _mountMemoryRoutes(Router router) {
    router.mount(
      '/',
      searchInspectionRoutes(
        inspectMemory: _observability.inspectMemorySearch,
        conversations: _observability.conversationSearch,
      ).call,
    );
    final memStatus = _observability.memoryStatusService;
    final wp = _core.config?.workspaceDir;
    if (memStatus != null && wp != null) {
      final memRouter = memoryRoutes(
        statusService: memStatus,
        workspaceDir: wp,
        pruneService: _memoryPruneService,
        adminService: _observability.memoryAdminService,
      );
      router.mount('/', memRouter.call);
    }
  }

  void _mountProviderRoutes(Router router) {
    final providerStatus = _observability.providerStatus;
    if (providerStatus != null) {
      final providerRouter = providerRoutes(providerStatus: providerStatus);
      router.mount('/', providerRouter.call);
    }
  }

  void _mountGoalRoutes(Router router) {
    final goalService = _tasks.goalService;
    if (goalService != null) {
      final goalRouter = goalRoutes(goalService);
      router.mount('/', goalRouter.call);
    }
  }

  /// The one project-mutation authority, shared by `/api/projects*` and the
  /// projects page's own mutating routes.
  late final ProjectMutationService? _projectMutations = switch (_tasks.projectService) {
    final ProjectService projects => ProjectMutationService(
      projects: projects,
      projectConfig: _core.config?.projects ?? const ProjectConfig.defaults(),
      containerEnabled: _core.config?.container.enabled ?? false,
      containerMountRoots: _projectRouteContainerMountRoots(projects),
      dataDir: _core.dataDir,
      ownedRoots: [?_core.config?.projectsClonesDir],
      tasks: _tasks.taskService,
      worktreeManager: _tasks.worktreeManager,
      taskFileGuard: _tasks.taskFileGuard,
      turns: _turn.turns,
    ),
    null => null,
  };

  void _mountProjectRoutes(Router router) {
    final ps = _tasks.projectService;
    final mutations = _projectMutations;
    if (ps != null && mutations != null) {
      final projectRouter = projectRoutes(ps, mutations: mutations);
      router.mount('/', projectRouter.call);
    }
  }

  List<String> _projectRouteContainerMountRoots(ProjectService projects) {
    // `_local` is the runtime's local repository, the one SecurityWiring mounts at `/project`.
    final localRepository = projects.localProject?.localPath;
    final localRoot = localRepository == null ? null : p.normalize(p.absolute(localRepository));
    final config = _core.config;
    if (config == null) return [?localRoot];

    final roots = <String>{
      ?localRoot,
      if (config.projectsClonesDir.trim().isNotEmpty) p.normalize(p.absolute(config.projectsClonesDir)),
      ..._configuredLocalPathRoots(config),
    };
    return roots.toList(growable: false);
  }

  Iterable<String> _configuredLocalPathRoots(DartclawConfig config) sync* {
    final clonesDir = p.normalize(p.absolute(config.projectsClonesDir));
    for (final definition in config.projects.definitions.values) {
      final localPath = definition.localPath?.trim();
      if (localPath == null || localPath.isEmpty) {
        continue;
      }
      final normalizedLocalPath = p.normalize(p.absolute(localPath));
      if (p.equals(normalizedLocalPath, clonesDir) || p.isWithin(clonesDir, normalizedLocalPath)) {
        continue;
      }
      yield normalizedLocalPath;
    }
  }

  void _mountTaskRoutes(Router router) {
    final taskService = _tasks.taskService;
    final eventBus = _observability.eventBus;
    if (taskService != null && eventBus != null) {
      final taskSseRouter = taskSseRoutes(
        taskService,
        eventBus,
        observer: _tasks.runnerObserver,
        projects: _tasks.projectService,
        progressTracker: _tasks.progressTracker,
        workflows: _web.workflowService,
      );
      router.mount('/', taskSseRouter.call);
      final taskRouter = taskRoutes(
        taskService,
        turns: _turn.turns,
        reviewService: _tasks.taskReviewService,
        worktreeManager: _tasks.worktreeManager,
        taskFileGuard: _tasks.taskFileGuard,
        mergeExecutor: _tasks.mergeExecutor,
        projectService: _tasks.projectService,
        dataDir: _core.dataDir,
        threadBindingStore: _channels.threadBindingStore,
        channelManager: _channels.channelManager,
        mergeStrategy: _tasks.mergeStrategy ?? 'squash',
        baseRef: _tasks.baseRef ?? 'main',
        creationService: _taskCreationService,
        actionService: _taskActionService,
      );
      router.mount('/', taskRouter.call);
    }
    final ts = _tasks.traceService;
    if (ts != null) {
      router.mount('/', traceRoutes(ts).call);
    }
    final feedback = _tasks.reviewFeedbackRepository;
    if (feedback != null) {
      router.mount('/', reviewFeedbackRoutes(feedback).call);
    }
    final runMetrics = _tasks.runMetrics;
    if (runMetrics != null) {
      router.mount('/', runMetricsRoutes(runMetrics).call);
    }
  }

  void _mountEmergencyStopRoutes(Router router) {
    final taskService = _tasks.taskService;
    final eventBus = _observability.eventBus;
    final sseBroadcast = _observability.sseBroadcast;
    if (taskService == null || eventBus == null || sseBroadcast == null) return;
    registerEmergencyStopRoutes(
      router,
      turnManagerGetter: () => _turn.turns,
      taskService: taskService,
      eventBus: eventBus,
      sseBroadcast: sseBroadcast,
    );
  }

  void _mountWorkflowRoutes(Router router) {
    final wf = _web.workflowService;
    final ts = _tasks.taskService;
    final ds = _web.workflowDefinitionSource;
    final control = _web.workflowRunControl;
    if (wf != null && ts != null && ds != null && control != null) {
      final workflowRouter = workflowRoutes(
        wf,
        ts,
        ds,
        runControl: control,
        projects: _tasks.projectService,
        eventBus: _observability.eventBus,
        config: _core.config ?? const DartclawConfig.defaults(),
      );
      router.mount('/', workflowRouter.call);
    }
  }

  void _mountGoogleChatSubscriptionRoutes(Router router) {
    final subRouter = googleChatSubscriptionRoutes(
      subscriptionManager: _channels.spaceEventsWiring?.subscriptionManager,
    );
    router.mount('/', subRouter.call);
  }

  void _mountRunnerRoutes(Router router) {
    final observer = _tasks.runnerObserver;
    if (observer != null) {
      final runnerRouter = runnerRoutes(observer);
      router.mount('/', runnerRouter.call);
    }
  }

  void _mountSessionRoutes(Router router) {
    final configuredProvider = _core.config?.agent.provider.trim().toLowerCase();
    final defaultProvider = configuredProvider == null || configuredProvider.isEmpty ? 'claude' : configuredProvider;
    final showChannels =
        _channels.whatsAppChannel != null ||
        _channels.signalChannel != null ||
        _channels.googleChatWebhookHandler?.channel != null;
    final tasksEnabled = _tasks.taskService != null && _observability.eventBus != null;
    final sidebarBuilder = SidebarDataBuilder(
      sessions: _core.sessions,
      kvService: _core.kvService,
      defaultProvider: defaultProvider,
      showChannels: showChannels,
      tasksEnabled: tasksEnabled,
      taskService: _tasks.taskService,
      workflowService: _web.workflowService,
      inbox: _web.inboxService,
    );
    String buildSidebarHtml({required SidebarData sidebarData, List<NavItem> navItems = const []}) {
      final resolvedNavItems = navItems.isEmpty ? _pageRegistry.navItems(activePage: '') : navItems;
      return buildSidebar(sidebarData: sidebarData, navItems: resolvedNavItems, appName: _appName);
    }

    final sessionRouter = sessionRoutes(
      _core.sessions,
      _core.messages,
      _turn.turns,
      resetService: _core.resetService,
      redactor: _core.redactor,
      projectService: _tasks.projectService,
      ownerWorkspaceDir: _core.config?.workspaceDir ?? _core.sessions.baseDir,
      contextCapabilities: _core.effectiveContextCapabilities,
      modelCatalogues: _core.modelCatalogues,
      defaultProvider: defaultProvider,
      temporaryConversationCapability: _core.temporaryConversationCapability,
      logicalAgentSessions: _core.logicalAgentSessions,
      sidebarData: sidebarBuilder.build,
      buildSidebarHtml: buildSidebarHtml,
      sseBroadcast: _observability.sseBroadcast,
      inboxService: _web.inboxService,
      conversationSearch: _web.conversationSearch,
      commandCatalog: _web.commandCatalog,
      sessionFindings: _web.sessionFindings,
      onConversationCreated: (conversation) => _conversation = conversation,
    );
    router.mount('/', sessionRouter.call);
  }

  void _mountWebRoutes(Router router) {
    final webRouter = webRoutes(
      _core.sessions,
      _core.messages,
      sessionSummaries: _web.sessionFindings != null,
      workerStateGetter: () => _core.worker.state,
      tokenService: _core.tokenService,
      gatewayToken: _core.gatewayToken,
      healthService: _core.healthService,
      whatsAppChannel: _channels.whatsAppChannel,
      signalChannel: _channels.signalChannel,
      googleChatChannel: _channels.googleChatWebhookHandler?.channel,
      guardChain: _core.guardChain,
      turns: _turn.turns,
      runtimeConfig: _core.runtimeConfig,
      memoryStatusService: _observability.memoryStatusService,
      memoryAdminService: _observability.memoryAdminService,
      memoryPruneService: _memoryPruneService,
      memoryIndex: _observability.memoryIndex,
      kgService: _web.kgService,
      knowledgeReadAuthorityGetter: _web.knowledgeReadAuthorityGetter,
      cookieSecure: _core.config?.auth.cookieSecure ?? false,
      trustedProxies: _core.config?.auth.trustedProxies ?? const [],
      rateLimiter: _authRateLimiter,
      dataDir: _core.dataDir,
      contentGuardProvider: _web.contentGuardProvider,
      contentGuardModel: _web.contentGuardModel,
      contentGuardFailOpen: _web.contentGuardFailOpen,
      schedulingJobs: _web.schedulingJobs,
      systemJobNames: _web.systemJobNames,
      pageRegistry: _pageRegistry,
      config: _core.config,
      taskService: _tasks.taskService,
      taskCreationService: _taskCreationService,
      taskActionService: _taskActionService,
      goalService: _tasks.goalService,
      projectService: _tasks.projectService,
      projectMutations: _projectMutations,
      eventBus: _observability.eventBus,
      runnerObserver: _tasks.runnerObserver,
      kvService: _core.kvService,
      traceService: _tasks.traceService,
      taskEventService: _tasks.taskEventService,
      progressTracker: _tasks.progressTracker,
      threadBindingStore: _channels.threadBindingStore,
      workflowService: _web.workflowService,
      workflowDefinitionSource: _web.workflowDefinitionSource,
      contextCapabilities: _core.effectiveContextCapabilities,
      modelCatalogues: _core.modelCatalogues,
    );
    router.mount('/', webRouter.call);
  }

  Handler _buildPipeline(Router router) {
    var pipeline = const Pipeline()
        .addMiddleware(logRequests(logger: _sanitizedLogger))
        .addMiddleware(securityHeadersMiddleware(enableHsts: _core.config?.gateway.hsts ?? false))
        .addMiddleware(_corsMiddleware());
    final tokenService = _core.tokenService;
    final gatewayToken = _core.gatewayToken;
    if (tokenService != null && gatewayToken != null) {
      final slack = _channels.slackChannel;
      final slackPublicPath = slack?.eventsHandler == null ? null : slack!.config.webhookPath;
      String? githubPublicPath;
      try {
        final githubConfig = _core.config?.extension<GitHubWebhookConfig>('github');
        if (githubConfig != null && githubConfig.enabled) {
          githubPublicPath = githubConfig.webhookPath;
        }
      } catch (_) {
        githubPublicPath = null; // Extension absent or malformed — omit public webhook path.
      }
      pipeline = pipeline.addMiddleware(
        authMiddleware(
          tokenService: tokenService,
          gatewayToken: gatewayToken,
          enabled: _core.authEnabled,
          cookieSecure: _core.config?.auth.cookieSecure ?? false,
          trustedProxies: _core.config?.auth.trustedProxies ?? const [],
          eventBus: _observability.eventBus,
          rateLimiter: _authRateLimiter,
          publicPaths: [
            // `/mcp` authenticates its own callers: a configured client's bearer
            // is not the gateway token, so this middleware would reject it
            // before the route could resolve it. `mcpRoute` carries the same
            // failed-auth throttle.
            '/mcp',
            ...?(_channels.googleChatWebhookHandler == null
                ? null
                : [_channels.googleChatWebhookHandler!.config.webhookPath]),
            ...?(githubPublicPath == null ? null : [githubPublicPath]),
            ...?(slackPublicPath == null ? null : [slackPublicPath]),
          ],
          publicPrefixes: const [],
        ),
      );
    } else if (!_core.authEnabled) {
      // No-auth mode (`auth_mode: none`): single-user local instance — grant
      // every request admin context so admin-gated routes remain usable.
      pipeline = pipeline.addMiddleware(localAdminMiddleware());
    }
    // Origin/Host guard: enforces same-origin browser writes after auth has
    // identified cookie and local-admin requests. Origin-less API clients pass.
    pipeline = pipeline.addMiddleware(
      originHostGuardMiddleware(localAdminHost: _core.config?.server.host ?? 'localhost'),
    );
    final cascade =
        Cascade(
              shouldCascade: (response) =>
                  (response.statusCode == 404 || response.statusCode == 405) &&
                  response.context[handledNotFoundContextKey] != true,
            )
            .add(router.call)
            .add(
              (_) => Response.notFound(
                errorPageTemplate(
                  404,
                  'Page Not Found',
                  'The requested page does not exist.',
                  appName: _appName,
                  sidebarHtml: _navOnlySidebarHtml(),
                  topbarHtml: pageTopbarTemplate(
                    title: 'Page Not Found',
                    restartBannerHtml: restartBannerHtml(_core.dataDir),
                  ),
                ),
                headers: htmlHeaders,
              ),
            );
    return pipeline.addHandler(cascade.handler);
  }

  /// The rail built from registered nav items alone, with no session rows.
  ///
  /// The 404 falls out of the router, so it has no request context and — more
  /// importantly — must not read the session store: a failure there would throw
  /// from inside the handler that exists to report failures.
  String _navOnlySidebarHtml() => buildSidebar(
    sidebarData: (
      main: null,
      dmChannels: const [],
      groupChannels: const [],
      activeEntries: const [],
      archivedEntries: const [],
      waitingCount: 0,
      showChannels: false,
      tasksEnabled: false,
      activeSessionId: null,
    ),
    navItems: _pageRegistry.navItems(activePage: ''),
    navOnly: true,
    appName: _appName,
  );
}
