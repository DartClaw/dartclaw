part of 'service_wiring.dart';

final _mcpToolsLog = Logger('DartclawRuntime');

Future<OutboundMcpPool?> _registerMcpTools(
  DartclawConfig config,
  _WiringContext ctx,
  DartclawServer server,
  HarnessWiring harness,
  StorageWiring storage,
  SecurityWiring security,
  TaskWiring task,
  ThreadBindingStore? threadBindingStore,
  ChannelManager? channelManager,
  SchedulingWiring scheduling,
  WorkflowDefinitionSource workflowDefinitions,
  WorkflowService workflowService,
  WorkflowRunControl workflowRunControl,
  config_tools.ConfigWriter configWriter, {
  required HarnessFactory harnessFactory,
  required ProjectService projects,
  GroupConfigResolver? allowlistRows,
  bool Function(AllowlistRowRef)? readerRowAllowed,
  required ChannelWorkAuthority workAuthority,
  required GroupEntry? Function(RunOrigin) currentChannelRow,
  required void Function(KgAddTool, PublicationGraphStore) bindPublicationWriter,
  OutboundMcpTransportFactory? outboundMcpTransportFactory,
}) async {
  // The chat actions the admin rule gates, in their tool form: the same rule and audit writers as the chat twins.
  final auditLogger = security.auditLogger;
  server.registerTool(TaskCreateTool(tasks: storage.taskService));
  server.registerTool(
    TaskReviewTool(reviews: task.taskReviewService, isAdmin: config.governance.isAdmin, auditLogger: auditLogger),
  );
  server.registerTool(TaskListTool(tasks: storage.taskService, authority: workAuthority));
  server.registerTool(
    ConversationLookupTool(
      sessions: storage.sessions,
      messages: storage.messages,
      search: storage.conversationSearch,
      currentChannelRow: currentChannelRow,
    ),
  );

  server.registerTool(ReviewListTool(tasks: storage.taskService, authority: workAuthority));
  // The binding tools register unconditionally: an absent store is reported at
  // call time, so their availability does not change with an operator toggle.
  server.registerTool(
    TaskBindTool(
      tasks: storage.taskService,
      bindings: threadBindingStore,
      channels: channelManager,
      authority: workAuthority,
      isAdmin: config.governance.isAdmin,
      auditLogger: auditLogger,
    ),
  );
  server.registerTool(
    TaskUnbindTool(
      tasks: storage.taskService,
      bindings: threadBindingStore,
      authority: workAuthority,
      isAdmin: config.governance.isAdmin,
      auditLogger: auditLogger,
    ),
  );
  // Registered whatever the store, as the binding tools are: the standalone file store has no feedback record, and
  // the tool reports that at call time.
  server.registerTool(
    FeedbackListTool(
      feedback: storage.reviewFeedbackRepository,
      tasks: storage.taskService,
      workflows: workflowService,
      authority: workAuthority,
    ),
  );
  // Registered whatever the store, like feedback_list: without the PostgreSQL proposal record it answers
  // improvement_not_enabled at call time.
  final improvement = ImprovementWiring.of(storage);
  server.registerTool(ImprovementSignalsTool(signals: improvement.signals, proposals: improvement.proposals));
  // Orchestration and content tools take caller identity from the dispatch,
  // through the shared canonical mapping on both host and container.
  // The only seam instance that carries the approval mode: model-originated
  // writes arrive here and nowhere else.
  final scheduleMutations = ScheduleMutationService(
    writer: configWriter,
    applyJobs: scheduling.applyJobs,
    reservedJobIds: () => scheduling.scheduleService?.builtInJobIds ?? const {},
    approval: config.scheduling.mutationApproval,
    pendingChanges: scheduling.pendingScheduleChanges,
  );
  server.registerTool(
    WorkflowRunTool(definitions: workflowDefinitions, workflows: workflowService, projects: projects),
  );
  server.registerTool(WorkflowListTool(definitions: workflowDefinitions));
  server.registerTool(WorkflowResumeTool(control: workflowRunControl));
  server.registerTool(WorkflowCancelTool(control: workflowRunControl));
  server.registerTool(WorkflowRequestChangesTool(control: workflowRunControl));
  server.registerTool(WorkflowStatusTool(workflows: workflowService, authority: workAuthority));
  server.registerTool(ScheduleListTool(mutations: scheduleMutations, schedules: scheduling.scheduleService));
  server.registerTool(
    AttachMediaTool(workspace: WorkspacePathGuard(config.workspaceDir), delivery: scheduling.deliveryService),
  );
  Future<ToolResult?> refuseTemporaryDurableWrite(McpCallerContext caller) async {
    final sessionId = caller.sessionId;
    if (sessionId == null) return null;
    final session = await storage.sessions.getSession(sessionId);
    if (session?.retention == ConversationRetention.process) {
      return const ToolResult.error('Temporary conversations cannot write durable knowledge');
    }
    return null;
  }

  final knowledgeWriteGate = KnowledgeWriteGate(
    isAdmin: config.governance.isAdmin,
    auditLogger: auditLogger,
    refuseFirst: refuseTemporaryDurableWrite,
  );

  for (final tool in harness.semanticMcpTools) {
    server.registerTool(tool);
  }
  // Register onboarding_complete only when onboarding is active at startup.
  // The single global MCP surface is shared with task/cron/channel agents;
  // the tool's onboardingActive flag refuses calls from non-onboarding contexts
  // even if registration were to occur (belt-and-suspenders).
  final onboardingFile = File('${config.workspaceDir}/ONBOARDING.md');
  final onboardingActive = onboardingFile.existsSync();
  if (onboardingActive) {
    server.registerTool(OnboardingCompleteTool(workspaceDir: config.workspaceDir, onboardingActive: true));
  }
  final sharedWiki = WikiSearchSource(workspaceDir: config.workspaceDir);
  final knowledgeReads = KnowledgeReadAuthority(
    kg: storage.kg,
    mcpClients: config.gateway.mcpClients,
    wiki: sharedWiki,
    inbox: KnowledgeInboxReadService(workspaceDir: config.workspaceDir),
    evidence: storage.evidence,
    evidenceSearch: storage.evidenceSearch,
    allowlistRows: allowlistRows,
    readerRowAllowed: readerRowAllowed,
    auditLogger: auditLogger,
  );
  harness.knowledgeReadAuthority = knowledgeReads;

  server.registerTool(
    ScheduleUpsertTool(
      mutations: scheduleMutations,
      restrictedReaderFor: knowledgeReads.restrictedReaderFor,
      schedules: scheduling.scheduleService,
    ),
  );
  server.registerTool(
    SessionsSpawnTool(sessions: harness.logicalAgentSessions, restrictedReaderFor: knowledgeReads.restrictedReaderFor),
  );
  server.registerTool(
    SessionsSendTool(sessions: harness.logicalAgentSessions, restrictedReaderFor: knowledgeReads.restrictedReaderFor),
  );

  server.registerTool(
    WikiWriteTool(
      authority: knowledgeReads,
      wiki: WikiPageStore(workspaceDir: config.workspaceDir),
      contextualWriteGuard: knowledgeWriteGate.guardFor('wiki_write'),
    ),
  );

  // KG write tools are registered without a principalProvider, so writes run as
  // the steward principal (`system`). The gateway token authenticates the
  // deployment rather than a person, so an owner write has no narrower principal
  // to carry. A named MCP client does carry one, but no write tool is in its
  // profile, so it can never reach these.
  final graphWriter = KgAddTool(
    kg: storage.kg,
    authority: knowledgeReads,
    auditLogger: auditLogger,
    contextualWriteGuard: knowledgeWriteGate.guardFor('kg_add'),
  );
  server.registerTool(graphWriter);
  if (storage.hostedTaskBackend case final backend?) {
    bindPublicationWriter(graphWriter, PostgresPublicationGraphStore(backend));
  }
  server.registerTool(KgQueryTool(authority: knowledgeReads));
  server.registerTool(KgTimelineTool(authority: knowledgeReads));
  server.registerTool(
    KgInvalidateTool(
      kg: storage.kg,
      authority: knowledgeReads,
      auditLogger: auditLogger,
      contextualWriteGuard: knowledgeWriteGate.guardFor('kg_invalidate'),
    ),
  );
  server.registerTool(KgContradictionsTool(authority: knowledgeReads));
  server.registerTool(
    ContextResearchTool(
      scopeResolver: (caller) async {
        final clientPrincipal = caller.authorityId.startsWith('mcp-client:');
        if (caller.knowledgeScope == McpKnowledgeScope.sharedOnly) {
          if (!clientPrincipal || caller.sessionId != null || caller.agentId != null || caller.taskId != null) {
            throw StateError('Shared-only research requires a named client identity');
          }
          return const ContextResearchScope.sharedOnly();
        }
        if (clientPrincipal) throw StateError('Named clients cannot acquire private research scope');
        final memory = await harness.memoryContextFor(caller);
        if (memory == null) {
          return const ContextResearchScope.sharedOnly();
        }
        return ContextResearchScope.private(
          principal: memory.principal,
          memorySearch: storage.searchBackendFor(memory.principal),
          memoryCorpus: memory.corpus,
        );
      },
      authority: knowledgeReads,
      sourceLinker: sourceLinkerFor(
        baseUrl: config.server.baseUrl,
        signed: config.gateway.authMode != 'none',
        key: harness.resolvedGatewayToken,
      ),
      synthesizer: ContextResearchTool.oneShotSynthesizer(harness.logicalAgentSessions),
      synthesisToolless: contextResearchSynthesisToolless(config, harnessFactory),
      metricsSink: (metrics) async {
        ctx.eventBus.fire(
          ContextResearchMetricsEvent(
            inputTokens: metrics.inputTokens,
            outputTokens: metrics.outputTokens,
            sourcesCount: metrics.sourcesCount,
            truncated: metrics.truncated,
            cacheBypass: metrics.cacheBypass,
            timestamp: DateTime.now(),
          ),
        );
      },
    ),
  );
  return _registerOutboundMcpTools(config, ctx, server, security, transportFactory: outboundMcpTransportFactory);
}

Future<OutboundMcpPool?> _registerOutboundMcpTools(
  DartclawConfig config,
  _WiringContext ctx,
  DartclawServer server,
  SecurityWiring security, {
  OutboundMcpTransportFactory? transportFactory,
}) async {
  final enabledRegistry = config.mcpServers.enabledRegistry;
  if (enabledRegistry.isEmpty) return null;

  final policy = _RuntimeOutboundMcpPolicy();
  for (final MapEntry(key: serverName, value: entry) in enabledRegistry.entries) {
    policy.allow(serverName, entry.allowTools);
  }
  final pool = OutboundMcpPool(
    mcpServers: config.mcpServers,
    credentials: config.credentials,
    transportFactory: transportFactory,
    guardDecisionHook: policy.decide,
    auditLogger: security.auditLogger,
    eventBus: ctx.eventBus,
    contentScan: security.contentScan,
  );
  try {
    var registered = 0;
    for (final MapEntry(key: serverName, value: entry) in enabledRegistry.entries) {
      final surfaceTools = entry.surfaceTools.toSet();
      if (surfaceTools.isEmpty) continue;
      final exposedTools = await _listedOutboundTools(pool, serverName);
      if (exposedTools == null) continue;
      for (final tool in exposedTools.where((tool) => surfaceTools.contains(tool.name))) {
        final adapter = OutboundMcpToolAdapter(
          serverName: serverName,
          tool: tool,
          pool: pool,
          callerProvider: _systemOutboundMcpCaller,
        );
        if (server.mcpHandler.toolNames.contains(adapter.name)) {
          throw StateError('Outbound MCP tool name collision: ${adapter.name}');
        }
        server.registerTool(adapter);
        registered++;
      }
    }
    _mcpToolsLog.info('Registered $registered outbound MCP tool(s)');
    return pool;
  } catch (error, stackTrace) {
    try {
      await pool.close();
    } catch (closeError, closeStackTrace) {
      _mcpToolsLog.warning(
        'Failed to close outbound MCP pool after startup error: $closeError',
        closeError,
        closeStackTrace,
      );
    }
    Error.throwWithStackTrace(error, stackTrace);
  }
}

Future<List<OutboundMcpTool>?> _listedOutboundTools(OutboundMcpPool pool, String serverName) async {
  try {
    return await pool.listTools(serverName, surfacedOnly: false);
  } on OutboundMcpException catch (error) {
    if (error.code == 'invalid_surface_tool') {
      throw StateError(error.message);
    }
    _mcpToolsLog.warning('Skipping outbound MCP server "$serverName": ${error.message}');
    return null;
  } catch (error) {
    _mcpToolsLog.warning('Skipping outbound MCP server "$serverName": $error');
    return null;
  }
}

final class _RuntimeOutboundMcpPolicy {
  Map<String, Set<String>> _allowlist = const {};

  void allow(String serverName, Iterable<String> toolNames) {
    _allowlist = {..._allowlist, serverName: Set.unmodifiable(toolNames)};
  }

  Future<OutboundMcpGuardDecision> decide(OutboundMcpGuardRequest request) async {
    final guard = EgressGuard(allowlist: _allowlist);
    final verdict = await guard.evaluate(
      GuardContext(
        hookPoint: 'outboundMcpToolsCall',
        toolName: 'tools/call',
        rawProviderToolName: request.toolName,
        toolInput: {'server': request.serverName, 'tool': request.toolName, 'arguments': request.arguments},
        sessionId: request.caller.sessionId,
        timestamp: DateTime.now(),
      ),
    );
    if (verdict.isBlock) return OutboundMcpGuardDecision.deny(verdict.message ?? 'Egress denied');
    return const OutboundMcpGuardDecision.allow();
  }
}

OutboundMcpCaller _systemOutboundMcpCaller() => const OutboundMcpCaller(sessionId: 'system', principal: 'system');
