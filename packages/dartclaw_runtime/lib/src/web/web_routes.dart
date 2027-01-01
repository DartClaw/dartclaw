import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager;
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_signal/dartclaw_signal.dart';
import 'package:dartclaw_slack/dartclaw_slack.dart' show SlackChannel;
import 'package:dartclaw_whatsapp/dartclaw_whatsapp.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowDefinitionSource, WorkflowService;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../auth/request_auth_context.dart' show requestHasAdminAccess;

import '../api/api_helpers.dart';
import '../api/session_routes_support.dart'
    show ModelCatalogueLookup, contextModelLabel, effectiveContextView, noModelCatalogues;
import '../auth/auth_rate_limiter.dart';
import '../auth/auth_utils.dart';
import '../auth/session_token.dart';
import '../auth/source_link_token.dart';
import '../auth/token_service.dart';
import '../health/health_service.dart';
import '../knowledge/knowledge_read_authority.dart';
import '../knowledge/wiki_source_read.dart';
import '../project/project_mutation_service.dart';
import '../templates/chat.dart';
import '../templates/components.dart';
import '../templates/error_page.dart';
import '../audit/audit_log_reader.dart';
import '../templates/audit_table.dart';
import '../templates/layout.dart';
import '../templates/login.dart';
import '../templates/memory_dashboard.dart';
import '../memory/memory_status_service.dart';
import '../memory/memory_admin_service.dart';
import '../memory/memory_prune_service.dart';
import '../session/session_display_title.dart';
import '../templates/session_info.dart';
import '../templates/sidebar.dart';
import '../templates/source_view.dart';
import '../templates/topbar.dart';
import '../templates/wiki_document.dart';
import '../runtime_config.dart';
import '../task/task_action_service.dart';
import '../task/task_creation_service.dart';
import '../task/task_service.dart';
import '../temporary_conversation_capability.dart';
import '../turn_manager.dart' show TurnManager, presentContextTelemetry;
import 'dashboard_page.dart';
import 'page_registry.dart';
import 'page_support.dart';
import 'pages/settings_page.dart';
import 'session_usage.dart';
import 'sidebar_data_builder.dart';
import 'sidebar_feature_visibility.dart';
import 'system_pages.dart';
import 'web_utils.dart';

/// Caps the unauthenticated login form read: a token and a next-path only.
const _maxLoginFormBytes = 8 * 1024;

/// HTML page routes for the web UI.
///
/// [workerState] is checked on session page load to show recovery banners.
///
/// SPA navigation: sidebar links send `HX-Request: true` with `hx-get`.
/// When an HTMX request arrives (and it is NOT a history restore), the server
/// returns only the `#main-content` fragment plus out-of-band `#topbar` and
/// `#sidebar` swaps — no full `<html>` document. History restore requests
/// (`HX-History-Restore-Request: true`) and non-HTMX requests receive the
/// full page.
Router webRoutes(
  SessionService sessions,
  MessageService messages, {
  bool sessionSummaries = false,
  TemporaryConversationCapability? temporaryConversationCapability,
  WorkerState? Function()? workerStateGetter,
  TokenService? tokenService,
  String? gatewayToken,
  bool cookieSecure = false,
  List<String> trustedProxies = const [],
  AuthRateLimiter? rateLimiter,
  HealthService? healthService,
  WhatsAppChannel? whatsAppChannel,
  SignalChannel? signalChannel,
  GoogleChatChannel? googleChatChannel,
  SlackChannel? slackChannel,
  GuardChain? guardChain,
  TurnManager? turns,
  RuntimeConfig? runtimeConfig,
  MemoryStatusService? memoryStatusService,
  MemoryAdminService? memoryAdminService,
  MemoryPruneService? memoryPruneService,
  FullTextIndex? memoryIndex,
  TemporalKnowledgeGraphService? kgService,
  KnowledgeReadAuthority? Function()? knowledgeReadAuthorityGetter,
  String? dataDir,
  String? contentGuardProvider,
  String? contentGuardModel,
  bool contentGuardFailOpen = false,
  List<Map<String, dynamic>> schedulingJobs = const [],
  List<String> systemJobNames = const [],
  PageRegistry? pageRegistry,
  DartclawConfig? config,
  TaskService? taskService,
  TaskCreationService? taskCreationService,
  TaskActionService? taskActionService,
  ProjectService? projectService,
  ProjectMutationService? projectMutations,
  EventBus? eventBus,
  KvService? kvService,
  TurnTraceService? traceService,
  TaskEventService? taskEventService,
  WorkflowService? workflowService,
  WorkflowDefinitionSource? workflowDefinitionSource,
  Map<String, EffectiveContextCapabilities> contextCapabilities = const {},
  ModelCatalogueLookup modelCatalogues = noModelCatalogues,
}) {
  final router = Router();
  final auditReader = dataDir != null ? AuditLogReader(dataDir: dataDir) : null;
  final appName = config?.server.name ?? 'DartClaw';
  final defaultProvider = ProviderIdentity.normalize(config?.agent.provider);
  final registry = pageRegistry ?? PageRegistry();
  final visibility = computeSidebarFeatureVisibility(
    config: config,
    hasChannels: whatsAppChannel != null || signalChannel != null || googleChatChannel != null || slackChannel != null,
    hasMemoryReviews: memoryAdminService?.findings != null,
    schedulingJobs: schedulingJobs,
  );
  if (pageRegistry == null) {
    registerSystemDashboardPages(
      registry,
      healthService: healthService,
      workerStateGetter: workerStateGetter,
      whatsAppChannel: whatsAppChannel,
      signalChannel: signalChannel,
      googleChatChannel: googleChatChannel,
      slackChannel: slackChannel,
      guardChain: guardChain,
      runtimeConfigGetter: () => runtimeConfig,
      memoryStatusServiceGetter: () => memoryStatusService,
      memoryAdminServiceGetter: () => memoryAdminService,
      memoryPruneServiceGetter: () => memoryPruneService,
      memoryIndexGetter: () => memoryIndex,
      kgServiceGetter: () => kgService,
      config: config,
      auditReader: auditReader,
      showMemory: visibility.showMemory,
      showScheduling: visibility.showScheduling,
      hasTaskService: taskService != null,
      showWorkflows: workflowService != null,
    );
  }
  final systemNav = registry.navItems(activePage: '');
  final sidebarBuilder = SidebarDataBuilder(
    sessions: sessions,
    kvService: kvService,
    defaultProvider: defaultProvider,
    showChannels: visibility.showChannels,
    tasksEnabled: taskService != null && eventBus != null,
    taskService: taskService,
    workflowService: workflowService,
  );
  final pageContext = PageContext(
    sessions: sessions,
    dataDir: dataDir,
    config: config,
    contentGuardProvider: contentGuardProvider,
    contentGuardModel: contentGuardModel,
    contentGuardFailOpen: contentGuardFailOpen,
    schedulingJobs: schedulingJobs,
    systemJobNames: systemJobNames,
    taskService: taskService,
    taskCreationService: taskCreationService,
    taskActionService: taskActionService,
    projectService: projectService,
    projectMutations: projectMutations,
    eventBus: eventBus,
    messages: messages,
    turns: turns,
    traceService: traceService,
    taskEventService: taskEventService,
    workflowService: workflowService,
    definitionSource: workflowDefinitionSource,
    sidebar: sidebarBuilder,
    restartBannerHtml: () => restartBannerHtml(dataDir),
    buildNavItems: ({required String activePage}) => registry.navItems(activePage: activePage),
  );

  // GET /login — render login page.
  router.get('/login', (Request request) {
    return Response.ok(
      loginPageTemplate(
        appName: appName,
        nextPath: _sanitizeNextPath(request.url.queryParameters['next']),
        tokenValue: request.url.queryParameters['token'],
      ),
      headers: htmlHeaders,
    );
  });

  // POST /login — validate token, set cookie, redirect.
  router.post('/login', (Request request) async {
    final ts = tokenService;
    final gt = gatewayToken;
    if (ts == null || gt == null) {
      return _redirect(request, '/');
    }

    final bodyResult = await readRequestBody(request, maxBytes: _maxLoginFormBytes);
    if (bodyResult.error != null) return bodyResult.error!;
    final params = Uri.splitQueryString(bodyResult.body!);
    final candidate = params['token'] ?? '';
    final nextPath = _sanitizeNextPath(params['next']);

    if (!ts.validateToken(candidate)) {
      final limited =
          recordFailedAuth(
            request,
            source: 'login',
            reason: 'invalid_login_token',
            rateLimiter: rateLimiter,
            eventBus: eventBus,
            trustedProxies: trustedProxies,
          ) !=
          null;
      return Response(
        limited ? 429 : 200,
        body: loginPageTemplate(
          error: limited ? 'Too many wrong tokens. Wait a minute, then try again.' : 'Invalid token',
          nextPath: nextPath,
          tokenValue: candidate,
          appName: appName,
        ),
        headers: htmlHeaders,
      );
    }
    rateLimiter?.reset(requestRemoteKey(request, trustedProxies: trustedProxies) ?? 'unknown');

    final sessionToken = createSessionToken(gt);
    return _redirect(
      request,
      nextPath ?? '/',
      extraHeaders: {'set-cookie': sessionCookieHeader(sessionToken, secure: cookieSecure)},
    );
  });

  // The settings form predates page-declared routes; its registered page is
  // still the only source of a writable surface.
  router.post('/settings', (Request request) async {
    final page = registry.resolve('/settings');
    final surface = page is SettingsPage ? page.settingsSurface : null;
    if (surface == null) return _htmlNotFound('Settings editing is not available on this server');
    return surface.handleSubmit(request);
  });

  // GET / — redirect to main session (guaranteed to exist after startup).
  router.get('/', (Request request) async {
    final mainSession = (await sessions.listSessions(type: SessionType.main)).firstOrNull;
    if (mainSession != null) {
      return _redirect(request, '/sessions/${mainSession.id}');
    }
    // Fallback: any session
    final all = await sessions.listSessions();
    if (all.isNotEmpty) {
      return _redirect(request, '/sessions/${all.first.id}');
    }

    final sidebarData = await pageContext.sidebar.build();
    final sidebar = buildSidebar(sidebarData: sidebarData, navItems: systemNav, appName: appName);
    final topbar = topbarTemplate(appName: appName, restartBannerHtml: restartBannerHtml(dataDir));
    final main = emptyAppStateTemplate(appName: appName);
    final bodyHtml = '<div class="shell" hx-history-elt>$sidebar<div class="shell-main">$topbar$main</div></div>';
    final page = layoutTemplate(title: appName, body: bodyHtml, appName: appName, scripts: standardShellScripts());

    return Response.ok(page, headers: htmlHeaders);
  });

  // GET /sessions/<id> — full page or SPA fragment.
  router.get('/sessions/<id>', (Request request, String id) async {
    try {
      final session = await sessions.getSession(id);
      if (session == null) return _htmlNotFound('Session not found: $id');

      final sidebarData = await pageContext.sidebar.build(activeSessionId: id);
      final conversationState = await sessions.getConversationState(id);
      final effectiveContext = await effectiveContextView(
        session,
        presentContextTelemetry(conversationState, id, turns),
        projectService,
        defaultProvider,
        contextCapabilities,
        catalogues: modelCatalogues,
        ownerWorkspaceDir: config?.workspaceDir,
      );
      final targetMessageId = request.url.queryParameters['message'];
      late final List<Message> msgs;
      late final bool hasEarlierMessages;
      DateTime? markerAfter;
      var targetUnavailable = false;
      if (targetMessageId != null) {
        try {
          msgs = await messages.getMessagesAroundWhere(
            id,
            targetMessageId,
            include: (message) => conversationState.includesMessage(message.id),
            before: 100,
            after: 99,
          );
        } on ArgumentError {
          msgs = const [];
        }
        targetUnavailable = msgs.isEmpty;
        final priorMessages = msgs.isEmpty
            ? const <Message>[]
            : await messages.getMessagesBeforeWhere(
                id,
                msgs.first.cursor,
                include: (message) => conversationState.includesMessage(message.id),
                count: 1,
              );
        hasEarlierMessages = priorMessages.isNotEmpty;
        markerAfter = priorMessages.lastOrNull?.createdAt;
      } else {
        final boundedMessages = await messages.getMessagesTailWhere(
          id,
          include: (message) => conversationState.includesMessage(message.id),
          count: 201,
        );
        hasEarlierMessages = boundedMessages.length > 200;
        markerAfter = hasEarlierMessages ? boundedMessages.first.createdAt : null;
        msgs = hasEarlierMessages ? boundedMessages.sublist(1) : boundedMessages;
      }
      final messageList = msgs
          .map(
            (m) => classifyMessage(
              id: m.id,
              role: m.role,
              content: m.content,
              metadata: m.metadata,
              senderName: null,
              createdAt: m.createdAt,
              cursor: m.cursor,
            ),
          )
          .toList();
      final earliestCursor = msgs.isEmpty ? null : msgs.first.cursor;

      final sidebar = buildSidebar(sidebarData: sidebarData, navItems: systemNav, appName: appName);
      final displayTitle = displaySessionTitle(session.title, session.type);
      // The crumb follows the same next-turn association as the rail and composer.
      final crumb = conversationState.nextContext;
      final crumbProject = crumb?.projectId == null ? null : await projectService?.get(crumb!.projectId!);
      final topbar = topbarTemplate(
        title: session.title,
        sessionId: id,
        sessionType: session.type,
        resetArchives: session.channelKey != null,
        temporaryRefusal: TemporaryConversationCapability.refusalFor(temporaryConversationCapability),
        appName: appName,
        restartBannerHtml: restartBannerHtml(dataDir),
        projectId: crumb?.projectId,
        projectName: crumbProject?.name ?? crumb?.projectId,
        providerLabel: crumb?.provider,
        model: crumb == null ? null : contextModelLabel(modelCatalogues(crumb.provider), crumb.model),
      );
      final msgsHtml = messagesHtmlFragment(
        messageList,
        conversationState: conversationState,
        markerAfter: markerAfter,
        effectiveContext: effectiveContext,
        approvalAvailable: (record) =>
            turns?.canResolveToolApproval(sessionId: id, turnId: record.turnId, requestId: record.id) ?? false,
      );
      // Restart state is persistent shell chrome and lives in the topbar slot;
      // these two are one-shot, session-scoped notices and stay page-local.
      final chatNoticeHtml = StringBuffer();
      if (workerStateGetter?.call() == WorkerState.crashed) {
        chatNoticeHtml.write(
          '<div class="banner banner-warning">Agent interrupted — the worker will restart on next message. '
          'Retry your message.'
          '<button class="dismiss" aria-label="Dismiss" data-icon="x"></button></div>',
        );
      }
      if (turns?.consumeRecoveryNotice(id) ?? false) {
        chatNoticeHtml.write(
          '<div class="banner banner-warning">This session recovered from an interrupted turn. '
          'Your conversation is intact.'
          '<button class="dismiss" aria-label="Dismiss" data-icon="x"></button></div>',
        );
      }
      if (targetUnavailable) {
        chatNoticeHtml.write(
          '<div class="banner banner-warning" role="status">That message is unavailable or no longer visible. '
          '<a href="/sessions/$id">Return to the conversation</a></div>',
        );
      }
      final isArchive = session.type == SessionType.archive;
      final turnStatus = turns?.turnStatus(id);
      final chat = chatAreaTemplate(
        sessionId: id,
        isTemporary: session.retention == ConversationRetention.process,
        canMove:
            session.type == SessionType.user &&
            session.channelKey == null &&
            session.retention == ConversationRetention.durable,
        temporaryEndState: sessions.temporaryEndState(id),
        messagesHtml: msgsHtml,
        hasTitle: session.type == SessionType.main || (session.title != null && session.title!.trim().isNotEmpty),
        chatNoticeHtml: chatNoticeHtml.toString(),
        readOnly: isArchive,
        canSummarize:
            sessionSummaries &&
            session.hasSearchableOrigin &&
            !isArchive &&
            session.originType != SessionType.channel &&
            requestHasAdminAccess(request),
        autofocus: messageList.isEmpty && !isArchive,
        isNewChatDraft:
            session.type == SessionType.user &&
            session.channelKey == null &&
            (session.provider == null || session.provider!.trim().isEmpty) &&
            (session.title == null || session.title!.trim().isEmpty) &&
            messageList.isEmpty &&
            !isActiveTurnStatusState(turnStatus?.state.name ?? 'idle'),
        earliestCursor: earliestCursor,
        hasEarlierMessages: hasEarlierMessages,
        turnStatus: turnStatus?.toJson(),
        targetMessageId: targetUnavailable ? null : targetMessageId,
        effectiveContext: effectiveContext,
      );

      if (wantsFragment(request)) {
        final documentTitle = documentTitleFragment(title: displayTitle, appName: appName);
        final response = htmlFragment('$documentTitle$chat$topbar$sidebar');
        return session.retention == ConversationRetention.process
            ? response.change(headers: {'cache-control': 'no-store'})
            : response;
      }

      final history = session.retention == ConversationRetention.process ? ' hx-history="false"' : ' hx-history-elt';
      final bodyHtml =
          '<div class="shell shell--chat"$history>$sidebar<div class="shell-main">$topbar$chat</div></div>';
      final page = layoutTemplate(
        title: displayTitle,
        body: bodyHtml,
        appName: appName,
        scripts: standardShellScripts(),
      );
      return Response.ok(
        page,
        headers: {...htmlHeaders, if (session.retention == ConversationRetention.process) 'cache-control': 'no-store'},
      );
    } catch (e) {
      return _htmlError('Failed to load session: $e');
    }
  });

  // GET /sessions/<id>/messages-html — message list fragment (HTMX swap target).
  router.get('/sessions/<id>/messages-html', (Request request, String id) async {
    try {
      final session = await sessions.getSession(id);
      if (session == null) return _htmlNotFound('Session not found: $id');

      final beforeCursor = int.tryParse(request.url.queryParameters['before'] ?? '');
      final state = await sessions.getConversationState(id);
      final count = beforeCursor == null ? 200 : 50;
      final boundedMessages = beforeCursor == null
          ? await messages.getMessagesTailWhere(
              id,
              include: (message) => state.includesMessage(message.id),
              count: count + 1,
            )
          : await messages.getMessagesBeforeWhere(
              id,
              beforeCursor,
              include: (message) => state.includesMessage(message.id),
              count: count + 1,
            );
      final hasEarlierMessages = boundedMessages.length > count;
      final msgs = hasEarlierMessages ? boundedMessages.sublist(1) : boundedMessages;
      final messageList = msgs
          .map(
            (m) => classifyMessage(
              id: m.id,
              role: m.role,
              content: m.content,
              metadata: m.metadata,
              senderName: null,
              createdAt: m.createdAt,
              cursor: m.cursor,
            ),
          )
          .toList();
      final earliestCursor = msgs.isEmpty ? null : msgs.first.cursor;
      final html = beforeCursor == null || messageList.isNotEmpty
          ? messagesHtmlFragment(
              messageList,
              conversationState: state,
              markerAfter: hasEarlierMessages ? boundedMessages.first.createdAt : null,
              includeTrailingMarkers: beforeCursor == null,
              approvalAvailable: (record) =>
                  turns?.canResolveToolApproval(sessionId: id, turnId: record.turnId, requestId: record.id) ?? false,
            )
          : '';

      return Response.ok(
        html,
        headers: {
          ...htmlHeaders,
          if (session.retention == ConversationRetention.process) 'cache-control': 'no-store',
          'x-dartclaw-earliest-cursor': earliestCursor?.toString() ?? '',
          'x-dartclaw-has-earlier-messages': '$hasEarlierMessages',
        },
      );
    } catch (e) {
      return _htmlError('Failed to load messages: $e');
    }
  });

  // GET /sessions/<id>/info — session info page.
  router.get('/sessions/<id>/info', (Request request, String id) async {
    try {
      final session = await sessions.getSession(id);
      if (session == null) return _htmlNotFound('Session not found: $id');

      final state = await sessions.getConversationState(id);
      final msgs = (await messages.getMessages(id))
          .where((message) => state.includesMessage(message.id))
          .toList(growable: false);

      final recentTurns = msgs.reversed
          .take(8)
          .map((m) {
            final text = m.content.replaceAll('\n', ' ');
            final excerpt = text.length > 80 ? '${text.substring(0, 80)}\u2026' : text;
            final h = m.createdAt.hour.toString().padLeft(2, '0');
            final min = m.createdAt.minute.toString().padLeft(2, '0');
            final isUser = m.role == 'user';
            return <String, String>{
              'time': '$h:$min',
              'roleLabel': isUser ? 'You' : 'Assistant',
              'roleClass': isUser ? 'turn-role-user' : 'turn-role-assistant',
              'excerpt': excerpt,
            };
          })
          .toList()
          .reversed
          .toList();

      final usage = await readSessionUsage(kvService, id, defaultProvider: defaultProvider);
      final page = sessionInfoTemplate(
        sessionId: id,
        sessionTitle: displaySessionTitle(session.title, session.type),
        messageCount: msgs.length,
        sidebarData: await pageContext.sidebar.build(),
        navItems: systemNav,
        createdAt: session.createdAt.toIso8601String(),
        defaultProvider: defaultProvider,
        provider: usage.provider,
        inputTokens: usage.inputTokens,
        outputTokens: usage.outputTokens,
        effectiveTokens: usage.effectiveTokens,
        reportedCostUsd: usage.reportedCostUsd,
        turnCount: usage.turnCount,
        costReportedTurnCount: usage.costReportedTurnCount,
        cachedInputTokens: usage.cachedInputTokens,
        restartBannerHtml: restartBannerHtml(dataDir),
        recentTurns: recentTurns,
        turnStatus: turns?.turnStatus(id).toJson(),
        appName: appName,
        effectiveContext: await effectiveContextView(
          session,
          presentContextTelemetry(state, id, turns),
          projectService,
          defaultProvider,
          contextCapabilities,
          catalogues: modelCatalogues,
          ownerWorkspaceDir: config?.workspaceDir,
        ),
      );

      return Response.ok(page, headers: htmlHeaders);
    } catch (e) {
      return _htmlError('Failed to load session info: $e');
    }
  });

  // GET /health-dashboard/audit — HTMX fragment for audit table polling, and
  // the full health page for a direct navigation. Rendered inline rather than
  // redirected: a redirect to /health-dashboard would drop page/verdict/guard.
  router.get('/health-dashboard/audit', (Request request) async {
    try {
      if (!wantsFragment(request)) {
        final healthPage = registry.resolve('/health-dashboard');
        if (healthPage == null) return _htmlNotFound('Health page not registered');
        return await healthPage.handler(request, pageContext);
      }

      final params = request.url.queryParameters;
      final page = int.tryParse(params['page'] ?? '') ?? 1;
      final verdict = params['verdict'];
      final guard = params['guard'];

      final auditPage =
          await auditReader?.read(page: page, verdictFilter: verdict, guardFilter: guard) ?? AuditPage.empty;

      final html = auditTableFragment(auditPage: auditPage, verdictFilter: verdict, guardFilter: guard);

      return Response.ok(html, headers: {...htmlHeaders, 'vary': 'HX-Request'});
    } catch (e) {
      return _htmlError('Failed to load audit table: $e');
    }
  });

  // GET /memory/content — HTMX fragment for 30s polling refresh.
  router.get('/memory/content', (Request request) async {
    try {
      final memService = memoryStatusService;
      if (memService == null) return _htmlError('Memory not configured');

      if (request.url.queryParameters.containsKey('corpus')) return Response.notFound('Memory selection unavailable');
      final status = await memService.getStatus();
      final fragment = memoryDashboardContentFragment(status: status, workspacePath: config?.workspaceDir ?? '');
      return htmlFragment(fragment);
    } catch (e) {
      return _htmlError('Failed to refresh memory data: $e');
    }
  });

  // Every rejection returns one indistinguishable 404 so the route cannot be
  // used to probe the workspace for existence, type, or reachability.
  router.get('/knowledge/wiki/<sourcePath|.*>', (Request request, String sourcePath) async {
    final workspaceDir = config?.workspaceDir;
    if (workspaceDir == null) return _wikiNotFound();
    final decoded = sourcePath.split('/').map(Uri.decodeComponent).join('/');
    final markdown = readContainedWikiPage(workspaceDir, decoded);
    if (markdown == null) return _wikiNotFound();

    final page = wikiDocumentTemplate(
      page: presentWikiPage(markdown, decoded),
      labels: WikiSearchSource.pageDomains(markdown),
      sidebarData: await pageContext.sidebar.build(),
      navItems: registry.navItems(activePage: 'Knowledge'),
      restartBannerHtml: restartBannerHtml(dataDir),
      appName: appName,
    );
    return Response.ok(page, headers: htmlHeaders);
  });

  // The link token is the credential. Visibility refusals do not spend the failed-auth budget.
  router.get(sourceLinkPath, (Request request) async {
    final unsigned = config?.gateway.authMode == 'none';
    if (config == null || (!unsigned && gatewayToken == null)) return _sourceUnavailable();
    final token = request.url.queryParameters['t'];
    final target = token == null ? null : validateSourceLinkToken(token, key: unsigned ? null : gatewayToken);
    if (target == null) {
      return recordFailedAuth(
            request,
            source: 'source_link',
            reason: token == null ? 'missing_source_token' : 'invalid_source_token',
            rateLimiter: rateLimiter,
            eventBus: eventBus,
            trustedProxies: trustedProxies,
          ) ??
          _sourceUnavailable();
    }

    return switch (await knowledgeReadAuthorityGetter?.call()?.openSourceLink(target)) {
      WikiSourceLinkRecord(:final locator, :final markdown) => Response.ok(
        wikiSourceViewTemplate(page: presentWikiPage(markdown, locator), appName: appName),
        headers: htmlHeaders,
      ),
      FactSourceLinkRecord(:final fact) => Response.ok(
        factSourceViewTemplate(
          entity: fact.entity,
          predicate: fact.predicate,
          value: fact.value,
          validFrom: fact.validFrom,
          validTo: fact.validTo,
          invalidatedAt: fact.invalidatedAt,
          appName: appName,
        ),
        headers: htmlHeaders,
      ),
      null => _sourceUnavailable(),
    };
  });

  for (final page in registry.pages) {
    Future<Response> servePage(Request request) async {
      try {
        return await page.handler(request, pageContext);
      } catch (e) {
        return _htmlError('Failed to load ${page.title}: $e');
      }
    }

    router.get(page.route, servePage);
    for (final declared in page.declaredRoutes) {
      router.add(declared.method, declared.path, servePage);
    }
  }

  return router;
}

String? _sanitizeNextPath(String? rawValue) {
  final trimmed = rawValue?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  if (!trimmed.startsWith('/')) return null;
  if (trimmed.startsWith('//')) return null;
  return trimmed;
}

// ---------------------------------------------------------------------------
// HTMX SPA helpers
// ---------------------------------------------------------------------------

/// Redirect helper: HTMX requests get `HX-Location` (client-side redirect),
/// non-HTMX requests get a standard 302.
Response _redirect(Request request, String path, {Map<String, String>? extraHeaders}) {
  final headers = <String, String>{...?extraHeaders};
  if (request.headers['HX-Request'] == 'true') {
    headers['HX-Location'] = path;
    return Response.ok('', headers: headers);
  }
  return Response.found(path, headers: headers);
}

Response _htmlNotFound(String message) =>
    Response.notFound(errorPageTemplate(404, 'Page Not Found', message), headers: htmlHeaders);

/// The single opaque rejection for `/knowledge/wiki/<path>`.
///
/// Every guard shares it so status, content type and body stay byte-identical
/// across missing workspace, bad locator, traversal, symlink escape and I/O
/// failure — no branch is distinguishable from the response.
Response _wikiNotFound() =>
    _htmlNotFound('Wiki source not found').change(context: const {handledNotFoundContextKey: true});

Response _sourceUnavailable() => Response.notFound(
  errorPageTemplate(404, 'Source Unavailable', 'This source is no longer available.'),
  headers: htmlHeaders,
  context: const {handledNotFoundContextKey: true},
);

Response _htmlError(String message) =>
    Response.internalServerError(body: errorPageTemplate(500, 'Internal Server Error', message), headers: htmlHeaders);
