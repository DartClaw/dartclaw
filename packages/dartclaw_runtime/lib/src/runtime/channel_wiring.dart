import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dartclaw_kernel/dartclaw_kernel.dart' as config_tools;
import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_signal/dartclaw_signal.dart';
import 'package:dartclaw_slack/dartclaw_slack.dart';
import 'package:dartclaw_whatsapp/dartclaw_whatsapp.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:meta/meta.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../conversation/turn_completion.dart' show channelReplayScope, TurnCompletion;
import '../concurrency/session_mutation_coordinator.dart';
import '../config/channel_config_resolver.dart' show channelAllowlists;
import '../config/message_queue_reconfigurer.dart';
import '../conversation/conversation_service.dart' show ConversationMutationException;
import '../conversation/session_findings.dart';
import '../knowledge/publication_graph_store.dart';
import '../knowledge/source_link_sharing.dart';
import '../mcp/mcp_caller_origin.dart';
import '../session/session_reset_service.dart' show ChannelResetBinding;
import '../task/channel_review_gate.dart';
import '../task/channel_work_authority.dart';
import '../turn_manager.dart' show executeReservedTurn;
import 'channel_agent_binding.dart';
import 'channel_development_admission.dart';
import 'channel_publication.dart';
import 'channel_session_summary.dart';
import 'channel_session_title.dart';
import 'channel_turn_attachments.dart';
import 'feedback_observer_factory.dart';
import 'model_resolver.dart';
import 'reserved_command_handler.dart';
import 'storage_wiring.dart';
import 'task_wiring.dart';

/// Constructs and exposes channel-layer services.
///
/// Owns channel manager, WhatsApp, Signal, Google Chat (including Space Events),
/// Slack, task notification subscriber, and the dispatch helpers used by channel turns.
class ChannelWiring {
  new({
    required this.config,
    required String dataDir,
    required int port,
    required EventBus eventBus,
    required StorageWiring storage,
    required TaskWiring task,
    required String resolvedConfigPath,
    ChannelAgentBinder? agentBinder,
    GuardAuditLogger? auditLogger,
    SessionResetService? resetService,
    this.sourceLinks,
  }) : _dataDir = dataDir,
       _port = port,
       _eventBus = eventBus,
       _storage = storage,
       _task = task,
       _resolvedConfigPath = resolvedConfigPath,
       _agentBinder = agentBinder,
       _auditLogger = auditLogger,
       _resetService = resetService;

  final DartclawConfig config;
  final String _dataDir;
  final int _port;
  final EventBus _eventBus;
  final StorageWiring _storage;
  final TaskWiring _task;
  final String _resolvedConfigPath;
  final ChannelAgentBinder? _agentBinder;
  final GuardAuditLogger? _auditLogger;
  final SessionResetService? _resetService;
  final SourceLinkSharing? sourceLinks;

  static final _log = Logger('ChannelWiring');

  GroupConfigResolver? _allowlistRows;
  ChannelManager? _channelManager;
  WhatsAppChannel? _whatsAppChannel;
  SignalChannel? _signalChannel;
  SlackChannel? _slackChannel;
  GoogleChatChannel? _googleChatChannel;
  GoogleChatWebhookHandler? _googleChatWebhookHandler;
  GoogleChatSpaceEventsWiring? _spaceEventsWiring;
  TaskNotificationSubscriber? _taskNotificationSubscriber;
  RunThreadBindingStore? _runThreadBindings;
  PauseController? _pauseController;
  String? _webhookSecret;
  ChannelManager? _fallbackDeliveryChannelManager;
  List<ChannelGroupConfig>? _channelGroupConfigs;
  ScopeReconciler? _scopeReconciler;
  final sessionMutations = SessionMutationCoordinator();
  late final SessionFindings sessionFindings;

  GroupConfigResolver? get allowlistRows => _allowlistRows;

  bool readerRowAllowed(AllowlistRowRef ref) {
    final manager = _channelManager;
    return manager != null && _readerChannel(manager, ref) != null;
  }

  Channel? _readerChannel(ChannelManager manager, AllowlistRowRef ref) {
    final channel = manager.channels.where((item) => item.type == ref.channelType).firstOrNull;
    final access = channelAllowlists(config).where((item) => item.type == ref.channelType && item.enabled).firstOrNull;
    if (channel == null || access == null) return null;
    final allowed = switch (ref.kind) {
      AllowlistKind.group =>
        access.groupAccess != GroupAccessMode.disabled && !manager.isGroupRevoked(ref.channelType, ref.rowId),
      AllowlistKind.dm =>
        access.dmAccess != DmAccessMode.disabled && (_dmAccess(channel)?.isAllowed(ref.rowId) ?? true),
    };
    return allowed ? channel : null;
  }

  ChannelManager? get channelManager => _channelManager;

  ChannelAgentBinding? bindingFor(GroupEntry? row) => _agentBinder?.bind(row);

  /// Resolves a channel route against the loaded row.
  GroupEntry? currentRowFor(RunOrigin origin) {
    final ref = origin.admittingRow;
    final manager = _channelManager;
    final chat = origin.chat;
    final sender = origin.senderId;
    if (ref == null ||
        manager == null ||
        chat == null ||
        chat.recipientId.isEmpty ||
        sender == null ||
        sender.isEmpty ||
        chat.channelType != ref.channelType.name ||
        origin.surface != chat.channelType) {
      return null;
    }
    final (:recipientId, :sessionKey, channelType: _) = chat;
    final channel = _readerChannel(manager, ref);
    if (channel == null) return null;
    final group = ref.kind == AllowlistKind.group ? recipientId : null;
    final key = SessionKey.parse(sessionKey);
    final message = ChannelMessage(
      channelType: ref.channelType,
      senderJid: sender,
      groupJid: group,
      text: '',
      metadata: {'spaceName': recipientId, threadIdMetadataKey: ?key.channelThreadId},
    );
    if (ref.rowId != (group ?? sender) ||
        channel.threadedNotifications?.extractThread(message.metadata) != origin.threadId ||
        !_canDeliver(manager, sessionKey, message, channel)) {
      return null;
    }
    return _allowlistRows?.rowFor(ref);
  }

  /// Requires stored work to match both the original route and its execution binding.
  GroupEntry? currentWorkRowFor(RunOrigin origin) {
    final proof = origin.workBindingProof;
    if (proof == null) return null;
    final row = currentRowFor(origin);
    if (row == null) return null;
    try {
      return _agentBinder?.workBindingProof(bindingFor(row)) == proof ? row : null;
    } on StateError {
      return null;
    } on ExecutionPolicyException {
      return null;
    }
  }

  /// Rechecks the same loaded grant used to admit channel replay.
  String? currentReplayScope(TurnProvenance? turn) {
    final row = currentRowFor(mcpCallerOrigin(turn));
    final policy = bindingFor(row)?.policy;
    return channelReplayScope(turn?.admittingRow, row, mode: policy?.mode, profile: policy?.containerProfile);
  }

  String? _currentFindingsScope(Session source, TurnProvenance provenance) {
    final key = SessionKey.parse(source.channelKey ?? '');
    final native = key.channelRoute;
    if (native == null ||
        key.groupMemberId != null ||
        key.scope == 'group' && native.threadId == null ||
        source.channelKey != provenance.sessionKey) {
      return null;
    }
    return currentReplayScope(provenance);
  }

  /// Reconstructs a scheduled source check from immutable route and sender evidence.
  TurnProvenance? findingsProvenance(Session source, String sender) {
    final sessionKey = source.channelKey;
    final manager = _channelManager;
    final rows = _allowlistRows;
    if (sessionKey == null || manager == null || rows == null) return null;
    final key = SessionKey.parse(sessionKey);
    final native = key.channelRoute;
    if (native == null || native.channelType == null) return null;
    final type = ChannelType.values.asNameMap()[native.channelType];
    if (type == null) return null;
    final (:reference, row: _) = _resolveAllowlistRow(
      rows,
      type,
      groupId: key.scope == 'group' ? native.recipientId : null,
      peerId: sender,
    );
    if (reference == null) return null;
    final thread = _readerChannel(
      manager,
      reference,
    )?.threadedNotifications?.extractThread({'spaceName': native.recipientId, threadIdMetadataKey: ?native.threadId});
    final turn = TurnProvenance.channel(
      channelType: type,
      recipientId: native.recipientId,
      threadId: thread,
      sessionKey: sessionKey,
      senderId: sender,
      admittingRow: reference,
    );
    return _currentFindingsScope(source, turn) == null ? null : turn;
  }

  RunOrigin _workCaller(ChannelMessage message, Channel channel) {
    final manager = _channelManager!;
    final rows = _allowlistRows!;
    final (:reference, :row) = _resolveAllowlistRow(
      rows,
      message.channelType,
      groupId: message.groupJid,
      peerId: message.senderJid,
    );
    return RunOrigin(
      surface: message.channelType.name,
      channelType: message.channelType.name,
      recipientId: resolveRecipientId(message),
      threadId: channel.threadedNotifications?.extractThread(message.metadata),
      sessionKey: manager.deriveSessionKey(message),
      senderId: message.senderJid,
      admittingRow: reference,
      requestId: message.id,
      workBindingProof: row == null ? null : _agentBinder?.workBindingProof(bindingFor(row)),
    );
  }

  ({String grant, RunOrigin origin, ChannelAgentBinding? binding, String? scope})? _queuedRoute(
    ChannelMessage message,
    Channel channel,
  ) {
    final origin = _workCaller(message, channel);
    final row = currentWorkRowFor(origin);
    if (row == null) return null;
    final binding = bindingFor(row);
    final scope = channelReplayScope(
      origin.admittingRow,
      row,
      mode: binding?.policy.mode,
      profile: binding?.policy.containerProfile,
    );
    return (grant: jsonEncode([origin.toJson(), scope]), origin: origin, binding: binding, scope: scope);
  }

  ChannelAgentBinding? bindingForChat(GroupEntry row) {
    final binding = bindingFor(row);
    if (!ChannelDevelopmentAdmission.allowsChat(row, binding)) {
      throw StateError(ChannelDevelopmentAdmission.useIsolatedChat);
    }
    return binding;
  }

  /// Revalidates the stored route against the loaded channel and its current binding.
  ChannelResetBinding resolveResetBinding(Session session, ChannelMessage? command, ChannelDmRoute? dmRoute) {
    final manager = _channelManager;
    const refusal = ConversationMutationException(
      409,
      'RESET_BINDING_CHANGED',
      'Conversation route or binding is unavailable',
    );
    if (manager == null) throw refusal;
    final sessionKey = session.channelKey!;
    final key = SessionKey.parse(sessionKey);
    final route = key.channelRoute;
    final typeName = route?.channelType ?? command?.channelType.name ?? dmRoute?.row.channelType.name;
    final channel = channelAllowlists(config).where((item) => item.type.name == typeName && item.enabled).firstOrNull;
    if (channel == null) throw refusal;
    final group = key.scope == 'group' ? route?.recipientId : null;
    final message =
        command ??
        ChannelMessage(
          channelType: channel.type,
          senderJid: dmRoute?.row.rowId ?? key.groupMemberId ?? route?.recipientId ?? '',
          groupJid: group,
          text: '',
          metadata: {'spaceName': ?dmRoute?.recipientId, threadIdMetadataKey: ?key.channelThreadId},
        );
    final row = manager.resolveRow(message);
    final ref = row == null
        ? null
        : AllowlistRowRef(channel.type, group == null ? AllowlistKind.dm : AllowlistKind.group, row.id);
    final loaded = manager.channels.where((item) => item.type == channel.type).firstOrNull;
    if ((dmRoute != null && command == null && (ref != dmRoute.row || _readerChannel(manager, dmRoute.row) == null)) ||
        manager.deriveSessionKey(message) != sessionKey ||
        manager.isGroupRevoked(channel.type, group) ||
        (group != null &&
            (channel.groupAccess == GroupAccessMode.disabled ||
                channel.groupAccess == GroupAccessMode.allowlist && row == null)) ||
        (group == null &&
            (channel.dmAccess == DmAccessMode.disabled || channel.dmAccess == DmAccessMode.allowlist && row == null))) {
      throw refusal;
    }
    final nextRoute = loaded == null ? null : collapsedDmRoute(sessionKey, ref, resolveRecipientId(message));
    return (binding: bindingFor(row), dmRoute: nextRoute);
  }

  /// Applies live `sessions.dm_scope`/`group_scope` changes to the scope [channelManager] derives keys from.
  /// Null until [wire] runs.
  ScopeReconciler? get scopeReconciler => _scopeReconciler;
  WhatsAppChannel? get whatsAppChannel => _whatsAppChannel;
  SignalChannel? get signalChannel => _signalChannel;
  SlackChannel? get slackChannel => _slackChannel;
  GoogleChatChannel? get googleChatChannel => _googleChatChannel;
  GoogleChatWebhookHandler? get googleChatWebhookHandler => _googleChatWebhookHandler;
  GoogleChatSpaceEventsWiring? get spaceEventsWiring => _spaceEventsWiring;
  TaskNotificationSubscriber? get taskNotificationSubscriber => _taskNotificationSubscriber;

  /// The thread of each run that posts to `workflow.chat_notifications`; `null` when that is not configured.
  RunThreadBindingStore? get runThreadBindings => _runThreadBindings;

  /// Whether persisted state shows the bot in a Google Chat thread: a conversation keyed to it, or the binding of a
  /// run that posts there.
  @visibleForTesting
  Future<bool> tookPartInGoogleChatThread(String spaceName, String threadName) async =>
      _runThreadBindings?.lookupByThread(ChannelType.googlechat.name, threadName) != null ||
      await _storage.sessions.hasGroupThread(
        channelType: ChannelType.googlechat.name,
        groupId: spaceName,
        threadId: threadName,
      );

  ChannelReviewHandler? _reviewHandler;

  /// The task review handler Google Chat cards reach: the task service's, behind the `governance.admin_senders` gate.
  /// Null until [wire] runs.
  @visibleForTesting
  ChannelReviewHandler? get reviewHandler => _reviewHandler;

  ChannelRunApprovalHandler? _runApprovalHandler;
  PublicationWriter? _publicationWriter;
  ChannelPublication? _publication;

  void bindPublicationWriter(KgAddTool tool, PublicationGraphStore graph) =>
      _publicationWriter = (tool: tool, graph: graph);

  Future<void> handlePublication(ThreadPublicationClick click) async => _publication?.handle(click);

  /// Binds the run-approval handler both adapters forward to. They capture [_forwardRunApproval] at
  /// construction, before the workflow service exists; until this runs, a click is answered as unavailable.
  void bindRunApprovals(ChannelRunApprovalHandler handler) => _runApprovalHandler = handler;

  /// The handler both adapters hold: [bindRunApprovals] decides what a click reaches.
  @visibleForTesting
  ChannelRunApprovalHandler get runApprovalHandler => _forwardRunApproval;

  Future<ChannelRunApprovalResult> _forwardRunApproval(ChannelRunApprovalRequest request) async {
    final handler = _runApprovalHandler;
    if (handler == null) return const ChannelRunApprovalFailed('Run approvals are unavailable');
    return handler(request);
  }

  PauseController? get pauseController => _pauseController;
  String? get webhookSecret => _webhookSecret;
  ChannelManager? get fallbackDeliveryChannelManager => _fallbackDeliveryChannelManager;
  List<ChannelGroupConfig> get channelGroupConfigs => _channelGroupConfigs ?? const [];

  /// Wires channel services. [turnManagerGetter] resolves lazily for emergency stop — the
  /// [TurnManager] is created after channel wiring but before any channel
  /// messages arrive, so lazy resolution is safe.
  Future<void> wire({
    required TurnManager Function() turnManagerGetter,
    required SseBroadcast sseBroadcast,
    required MessageRedactor? messageRedactor,
    required HealthService healthService,
    required ConfigNotifier configNotifier,
    BudgetEnforcer? budgetEnforcer,
  }) async {
    final sessions = _storage.sessions;
    final messages = _storage.messages;
    final taskService = _storage.taskService;
    sessionFindings = SessionFindings(
      sessions: sessions,
      messages: messages,
      corpusFor: (session) => _storage.memoryContextForWorkspace(session.workspace)?.corpus,
      projectionCurrent: (source) async {
        final context = _storage.memoryContextForWorkspace(source.workspace);
        if (context == null) return false;
        final status = await context.corpus.manifest();
        final health = await context.health.read(
          canonicalRevision: status.collectionRevision,
          canonicalFingerprint: status.fingerprint,
        );
        return health.isCurrent(status.collectionRevision, status.fingerprint);
      },
      extract: (source, state, input, provenance, check) =>
          turnManagerGetter().extractSessionFindings(source, state, input, provenance, check),
      channelScope: _currentFindingsScope,
      mutations: sessionMutations,
    );

    final reviewHandler = _reviewHandler = adminGatedReviewHandler(
      _task.reviewHandler,
      isAdmin: config.governance.isAdmin,
      auditLogger: _auditLogger,
    );

    final googleChatConfig = resolveChannelConfig<GoogleChatConfig>(config, ChannelType.googlechat);
    final whatsAppConfig = resolveChannelConfig<WhatsAppConfig>(config, ChannelType.whatsapp);
    final signalConfig = resolveChannelConfig<SignalConfig>(config, ChannelType.signal);
    final slackConfig = resolveChannelConfig<SlackConfig>(config, ChannelType.slack);

    final googleChatEnabled = googleChatConfig.enabled;
    final waEnabled = whatsAppConfig.enabled;
    final sigEnabled = signalConfig.enabled;
    final slackEnabled = slackConfig.enabled;

    final liveScopeConfig = LiveScopeConfig(config.sessions.scopeConfig);
    _scopeReconciler = ScopeReconciler(liveScopeConfig: liveScopeConfig)..subscribe(_eventBus);

    // The one row lookup, built before the channel manager so the session-key
    // derivation and the queue dispatcher consume the same rows.
    final rows = _allowlistRows = GroupConfigResolver.fromChannelEntries(
      {
        ChannelType.whatsapp: whatsAppConfig.groupAllowlist,
        ChannelType.signal: signalConfig.groupAllowlist,
        ChannelType.googlechat: googleChatConfig.groupAllowlist,
        ChannelType.slack: slackConfig.groupAllowlist,
      },
      dms: {
        ChannelType.whatsapp: whatsAppConfig.dmAllowlist,
        ChannelType.signal: signalConfig.dmAllowlist,
        ChannelType.googlechat: googleChatConfig.dmAllowlist,
        ChannelType.slack: slackConfig.dmAllowlist,
      },
    );

    if (config.workflow.chatNotifications != null) {
      final store = switch (_storage.kvService.backend) {
        final writer? => RunThreadBindingStore.postgres(writer),
        null => RunThreadBindingStore(File(p.join(_dataDir, 'thread-bindings.json'))),
      };
      await store.load();
      _runThreadBindings = store;
    }

    if (waEnabled || sigEnabled || googleChatEnabled || slackEnabled) {
      // Build per-sender rate limiter from governance config.
      final governance = config.governance;
      final perSenderLimiter = governance.rateLimits.perSender.enabled
          ? SlidingWindowRateLimiter(
              limit: governance.rateLimits.perSender.messages,
              window: Duration(minutes: governance.rateLimits.perSender.windowMinutes),
            )
          : null;

      // Build PauseController — in-memory pause state for admin /pause and /resume commands.
      final pauseController = PauseController();
      _pauseController = pauseController;
      final publication = _publication = ChannelPublication(
        findings: sessionFindings,
        writer: () => _publicationWriter,
        provenanceFor: findingsProvenance,
        currentScope: _currentFindingsScope,
        channelFor: (type) => _channelManager?.channels.where((channel) => channel.type == type).firstOrNull,
        isAdmin: config.governance.isAdmin,
        redactor: messageRedactor,
        sourceLinks: sourceLinks,
      );
      final sessionSummary = ChannelSessionSummary(
        sessions: sessions,
        findings: sessionFindings,
        originFor: _workCaller,
        currentScope: _currentFindingsScope,
        rateLimiter: perSenderLimiter,
        redactor: messageRedactor,
        sourceLinks: sourceLinks,
        publication: publication,
      );

      _channelManager = _buildChannelManager(
        config: config,
        googleChatConfig: googleChatConfig,
        slackConfig: slackConfig,
        liveScopeConfig: liveScopeConfig,
        rows: rows,
        sessions: sessions,
        messages: messages,
        turnManagerGetter: turnManagerGetter,
        redactor: messageRedactor,
        pauseController: pauseController,
        taskBridge: ChannelTaskBridge(
          // TurnManager resolved lazily — created after channel wiring but
          // before any inbound channel messages can arrive.
          reservedCommandHandler: (message, channel) async =>
              await sessionSummary.handle(message, channel) ??
              await ReservedCommandHandler.handle(
                message,
                channel,
                governance: governance,
                turnManagerGetter: turnManagerGetter,
                taskService: taskService,
                eventBus: _eventBus,
                sseBroadcast: sseBroadcast,
                pauseController: pauseController,
                replayPausedTurns: (drained) =>
                    ReservedCommandHandler.drainPauseQueue(drained: drained, queue: _channelManager!.queue),
                auditLogger: _auditLogger,
              ),
          perSenderRateLimiter: perSenderLimiter,
          isAdmin: governance.isAdmin,
          isReservedCommand: (text) => isReservedChannelCommand(text) || ChannelSessionSummary.recognizes(text),
        ),
      );
      _resetService?.bindChannelResolver(resolveResetBinding);
      configNotifier.register(MessageQueueReconfigurer(_channelManager!.queue));
    }

    if (waEnabled && _channelManager != null) {
      try {
        final webhookSecretBytes = List<int>.generate(16, (_) => Random.secure().nextInt(256));
        _webhookSecret = base64Url.encode(webhookSecretBytes).replaceAll('=', '');
        final webhookUrl = 'http://localhost:$_port/webhook/whatsapp?secret=$_webhookSecret';

        final gowaManager = GowaManager(
          executable: whatsAppConfig.gowaExecutable,
          host: whatsAppConfig.gowaHost,
          port: whatsAppConfig.gowaPort,
          dbUri: whatsAppConfig.gowaDbUri,
          webhookUrl: webhookUrl,
          osName: config.server.name,
        );
        final waChannel = WhatsAppChannel(
          gowa: gowaManager,
          config: whatsAppConfig,
          dmAccess: DmAccessController(mode: whatsAppConfig.dmAccess, allowlist: whatsAppConfig.dmIds.toSet()),
          mentionGating: MentionGating(
            requireMention: whatsAppConfig.requireMention,
            mentionPatterns: whatsAppConfig.mentionPatterns,
            ownJid: '',
          ),
          channelManager: _channelManager!,
          agentName: config.server.name,
        );
        _channelManager!.registerChannel(waChannel);
        _whatsAppChannel = waChannel;
        _log.info('WhatsApp channel registered');
      } catch (e) {
        _log.warning('Failed to initialize WhatsApp channel: $e');
      }
    }

    if (googleChatEnabled && _channelManager != null) {
      try {
        final activeChannelManager = _channelManager!;
        final audience = googleChatConfig.audience;
        if (audience == null) {
          throw StateError('Google Chat audience is required when the channel is enabled');
        }

        final credentialJson = await GcpAuthService.resolveCredentialJsonAsync(
          configValue: googleChatConfig.serviceAccount,
        );
        if (credentialJson == null) {
          throw StateError('Google Chat service account credentials could not be resolved');
        }

        final authClient = await GcpAuthService(
          serviceAccountJson: credentialJson,
          scopes: const ['https://www.googleapis.com/auth/chat.bot'],
        ).initialize();
        http.Client? reactionClient;
        if (googleChatConfig.reactionsAuth == ReactionsAuth.user) {
          final credentialStore = UserOAuthCredentialStore(dataDir: _dataDir);
          final userCredentials = credentialStore.load();
          if (userCredentials == null) {
            _log.warning(
              'reactions_auth is "user" but no user OAuth credentials found. '
              'Run "dartclaw google-auth" to authenticate. Continuing without a reactions user OAuth client.',
            );
          } else {
            final missingScopes = googleChatConfig.requiredReactionScopes.difference(userCredentials.scopes.toSet());
            if (missingScopes.isEmpty) {
              try {
                reactionClient = UserOAuthAuthService.createClient(credentials: userCredentials);
                _log.info('Google Chat reactions using user OAuth authentication');
              } catch (e) {
                _log.warning('Failed to create Google Chat reactions user OAuth client: $e');
              }
            } else {
              _log.warning(
                'Stored user OAuth credentials are missing required Google Chat reaction scopes: '
                '${missingScopes.join(', ')}. '
                'Run "dartclaw google-auth --force" to refresh them. Continuing without a reactions user OAuth client.',
              );
            }
          }
        }
        final googleChatDmAccess = DmAccessController(
          mode: googleChatConfig.dmAccess,
          allowlist: googleChatConfig.dmIds.toSet(),
        );
        final googleChatMentionGating = MentionGating(
          requireMention: googleChatConfig.requireMention,
          mentionPatterns: const [],
          ownJid: googleChatConfig.botUser ?? '',
        );
        final channel = GoogleChatChannel(
          config: googleChatConfig,
          restClient: GoogleChatRestClient(authClient: authClient, reactionClient: reactionClient),
          channelManager: activeChannelManager,
          dmAccess: googleChatDmAccess,
          mentionGating: googleChatMentionGating,
          tookPartInThread: tookPartInGoogleChatThread,
        );

        final slashCommandParser = const SlashCommandParser();
        final slashCommandHandler = SlashCommandHandler(
          taskService: taskService,
          sessionService: sessions,
          channelManager: activeChannelManager,
          resetService: _resetService,
          workGrantFor: (groupId, peerId) {
            final (:reference, :row) = _resolveAllowlistRow(
              rows,
              ChannelType.googlechat,
              groupId: groupId,
              peerId: peerId,
            );
            return (
              reference: reference,
              bindingProof: row == null ? null : _agentBinder?.workBindingProof(bindingFor(row)),
            );
          },
          budgetEnforcer: budgetEnforcer,
          pauseController: _pauseController,
          onEmergencyStop: (stoppedBy) => EmergencyStopHandler(
            turnManager: turnManagerGetter(),
            taskService: taskService,
            eventBus: _eventBus,
            sseBroadcast: sseBroadcast,
          ).execute(stoppedBy: stoppedBy),
          isAdmin: config.governance.isAdmin,
          onDrain: (drained) =>
              ReservedCommandHandler.drainPauseQueue(drained: drained, queue: activeChannelManager.queue),
        );

        // Phase 1: Create dedup + subscription manager before webhook handler.
        MessageDeduplicator? deduplicator;
        WorkspaceEventsManager? subscriptionManager;
        if (googleChatConfig.spaceEvents.enabled && googleChatConfig.pubsub.isConfigured) {
          // Workspace Events subscriptions authenticate solely via user OAuth.
          // On missing/insufficient credentials the helper logs an actionable
          // error and returns null; there is no service-account fallback.
          final spaceEventsAuthClient = resolveSpaceEventsUserOAuthClient(
            spaceEvents: googleChatConfig.spaceEvents,
            dataDir: _dataDir,
            log: _log,
          );
          if (spaceEventsAuthClient != null) {
            try {
              deduplicator = MessageDeduplicator();
              subscriptionManager = WorkspaceEventsManager(
                authClient: spaceEventsAuthClient,
                config: googleChatConfig.spaceEvents,
                dataDir: _dataDir,
                discoverSpaces: channel.restClient.listSpaces,
              );
              _log.info('Space Events infrastructure initialized (dedup + subscription manager)');
            } catch (e) {
              _log.warning('Failed to initialize Space Events infrastructure: $e – space events disabled');
              deduplicator = null;
              subscriptionManager = null;
            }
          }
        } else if (googleChatConfig.spaceEvents.enabled && !googleChatConfig.pubsub.isConfigured) {
          _log.warning(
            'space_events.enabled is true but pubsub is not configured – '
            'Space Events disabled. Configure pubsub.project_id and pubsub.subscription.',
          );
        }

        final webhookHandler = GoogleChatWebhookHandler(
          channel: channel,
          jwtVerifier: GoogleChatJwtVerifier(audience: audience),
          config: googleChatConfig,
          channelManager: activeChannelManager,
          reviewHandler: reviewHandler,
          runApprovalHandler: _forwardRunApproval,
          publicationHandler: handlePublication,
          dmAccess: googleChatDmAccess,
          mentionGating: googleChatMentionGating,
          eventBus: _eventBus,
          trustedProxies: config.auth.trustedProxies,
          slashCommandParser: slashCommandParser,
          slashCommandHandler: slashCommandHandler,
          deduplicator: deduplicator,
          subscriptionManager: subscriptionManager,
        );

        // Phase 2: Create PubSubClient + full space events wiring.
        // Pub/Sub pull only needs the pubsub scope (GCP IAM, not user delegation).
        if (deduplicator != null && subscriptionManager != null) {
          try {
            final adapter = CloudEventAdapter(botUser: googleChatConfig.botUser);
            final pubsubAuthClient = await GcpAuthService(
              serviceAccountJson: credentialJson,
              scopes: const ['https://www.googleapis.com/auth/pubsub'],
            ).initialize();
            final pubSubClient = PubSubClient.fromConfig(
              authClient: pubsubAuthClient,
              config: googleChatConfig.pubsub,
              onMessage: (message) async {
                final wiring = _spaceEventsWiring;
                if (wiring == null) return true;
                return wiring.processMessage(message);
              },
            );
            _spaceEventsWiring = GoogleChatSpaceEventsWiring(
              pubSubClient: pubSubClient,
              subscriptionManager: subscriptionManager,
              adapter: adapter,
              deduplicator: deduplicator,
              channelManager: activeChannelManager,
              channel: channel,
            );
            _log.info('Space Events Pub/Sub wiring created');

            // Inject Pub/Sub health reporter now that wiring is available.
            final activeSubManager = subscriptionManager;
            healthService.pubsubReporter = PubSubHealthReporter(
              client: pubSubClient,
              subscriptionCount: () => activeSubManager.activeSubscriptionCount,
              enabled: true,
            );
          } catch (e) {
            _log.warning('Failed to create Space Events Pub/Sub wiring: $e');
          }
        }

        activeChannelManager.registerChannel(channel);
        _googleChatChannel = channel;
        _googleChatWebhookHandler = webhookHandler;
        _log.info('Google Chat channel registered');
      } catch (e) {
        _log.warning('Failed to initialize Google Chat channel: $e');
      }
    }

    // Signal channel wiring — must come after Google Chat (configWriter needed).
    final configWriter = config_tools.ConfigWriter(configPath: _resolvedConfigPath);

    if (sigEnabled && _channelManager != null) {
      try {
        final sidecar = SignalCliManager(
          executable: signalConfig.executable,
          host: signalConfig.host,
          port: signalConfig.port,
          phoneNumber: signalConfig.phoneNumber,
          onRegistered: (phone) {
            _log.info('Signal: writing registered phone $phone to config');
            unawaited(
              configWriter
                  .updateFields({'channels.signal.phone_number': phone})
                  .catchError((Object e) => _log.warning('Failed to write Signal phone to config', e)),
            );
          },
        );

        final sigDmAccess = DmAccessController(mode: signalConfig.dmAccess, allowlist: signalConfig.dmIds.toSet());
        final sigMentionGating = MentionGating(
          requireMention: signalConfig.requireMention,
          mentionPatterns: signalConfig.mentionPatterns,
          ownJid: signalConfig.phoneNumber,
        );

        final sigChannel = SignalChannel(
          sidecar: sidecar,
          config: signalConfig,
          dmAccess: sigDmAccess,
          mentionGating: sigMentionGating,
          channelManager: _channelManager!,
          dataDir: _dataDir,
        );
        _channelManager!.registerChannel(sigChannel);
        _signalChannel = sigChannel;
        _log.info('Signal channel registered');
      } catch (e) {
        _log.warning('Failed to initialize Signal channel: $e');
      }
    }

    if (slackEnabled && _channelManager != null) {
      try {
        final events = slackConfig.mode == 'events';
        String? secretOf(String? name) {
          final secret = config.credentials[name ?? '']?.secret;
          return secret == null || secret.isEmpty ? null : secret;
        }

        final botToken = secretOf(slackConfig.botTokenCredential);
        final appToken = events ? null : secretOf(slackConfig.appTokenCredential);
        final signingSecret = events ? secretOf(slackConfig.signingSecretCredential) : null;
        if (botToken == null || (events ? signingSecret == null : appToken == null)) {
          throw StateError('channels.slack credentials do not resolve to a value');
        }
        messageRedactor?.registerLiterals([botToken, ?appToken, ?signingSecret]);
        final slackChannel = SlackChannel(
          config: slackConfig,
          api: SlackWebApiClient(botToken: botToken, appToken: appToken),
          mode: slackConfig.mode,
          signingSecret: signingSecret,
          runApprovalHandler: _forwardRunApproval,
          publicationHandler: handlePublication,
          dmAccess: DmAccessController(mode: slackConfig.dmAccess, allowlist: slackConfig.dmIds.toSet()),
          mentionGating: MentionGating(
            requireMention: slackConfig.requireMention,
            mentionPatterns: slackConfig.mentionPatterns,
            ownJid: '',
          ),
          channelManager: _channelManager!,
        );
        _channelManager!.registerChannel(slackChannel);
        _slackChannel = slackChannel;
        healthService.slackReporter = slackChannel.healthReporter;
        _log.info('Slack channel registered');
      } catch (e) {
        _log.warning('Failed to initialize Slack channel: $e');
      }
    }

    if (_channelManager case final manager? when pauseController != null && manager.queue.claims != null) {
      final claims = manager.queue.claims!;
      for (final held in await claims.held()) {
        if (manager.restoreHeld(
          held.message,
          held.grant,
          (message, channel) => _queuedRoute(message, channel)?.grant,
        )) {
          _pauseController!.pause('recovery');
        } else {
          await claims.decline(held.message);
        }
      }
    }

    if (_channelManager != null) {
      _taskNotificationSubscriber = TaskNotificationSubscriber(
        tasks: taskService,
        channelManager: _channelManager!,
        authority: ChannelWorkAuthority(currentWorkRowFor),
        baseUrl: config.server.baseUrl,
        sourceLinks: sourceLinks,
      );
      _taskNotificationSubscriber!.subscribe(_eventBus);
    }

    // Build per-channel group configs for GroupSessionInitializer.
    final groupConfigs = <ChannelGroupConfig>[];
    if (_whatsAppChannel != null) {
      final waConf = _whatsAppChannel!.config;
      groupConfigs.add(
        ChannelGroupConfig(
          channelType: 'whatsapp',
          groupAccessEnabled: waConf.groupAccess != GroupAccessMode.disabled,
          groupEntries: waConf.groupAllowlist,
        ),
      );
    }
    if (_signalChannel != null) {
      final sigConf = _signalChannel!.config;
      groupConfigs.add(
        ChannelGroupConfig(
          channelType: 'signal',
          groupAccessEnabled: sigConf.groupAccess != GroupAccessMode.disabled,
          groupEntries: sigConf.groupAllowlist,
        ),
      );
    }
    if (_googleChatChannel != null) {
      final gcConf = _googleChatChannel!.config;
      groupConfigs.add(
        ChannelGroupConfig(
          channelType: 'googlechat',
          groupAccessEnabled: gcConf.groupAccess != GroupAccessMode.disabled,
          groupEntries: gcConf.groupAllowlist,
        ),
      );
    }
    _channelGroupConfigs = groupConfigs;
  }

  /// Builds the shared [ChannelManager] used by all messaging channels.
  ///
  /// The dispatcher resolves [turnManagerGetter] lazily because turns are
  /// wired after channels and before inbound messages can arrive.
  ChannelManager _buildChannelManager({
    required DartclawConfig config,
    required GoogleChatConfig googleChatConfig,
    required SlackConfig slackConfig,
    required LiveScopeConfig liveScopeConfig,
    required GroupConfigResolver rows,
    required SessionService sessions,
    required MessageService messages,
    required TurnManager Function() turnManagerGetter,
    MessageRedactor? redactor,
    ChannelTaskBridge? taskBridge,
    PauseController? pauseController,
  }) {
    late final ChannelManager manager;
    if (messages.conversations?.attachments case final store?) {
      store.channelAccess = (source, sender, scope) {
        final turn = findingsProvenance(source, sender);
        return turn != null && currentReplayScope(turn) == scope;
      };
    }
    bool canDeliver(String sessionKey, ChannelMessage message, Channel channel) =>
        _canDeliver(manager, sessionKey, message, channel);

    final claims = messages.conversations == null ? null : ChannelClaims(messages.conversations!.backend);
    final messageQueue = MessageQueue(
      claims: claims,
      canDeliver: canDeliver,
      debounceWindow: config.channels.debounceWindow,
      maxConcurrentTurns: config.server.maxParallelTurns,
      maxQueueDepth: config.channels.maxQueueDepth,
      maxQueued: config.governance.rateLimits.perSender.maxQueued,
      pausedSenders: pauseController?.sendersFor,
      defaultRetryPolicy: config.channels.defaultRetryPolicy,
      queueStrategy: config.governance.queueStrategy,
      redactor: redactor,
      isAdmin: config.governance.isAdmin,
      turnObserver: FeedbackObserverFactory.build(
        googleChatConfig: googleChatConfig,
        slackConfig: slackConfig,
        redactor: redactor,
        sessions: sessions,
        turnManagerGetter: turnManagerGetter,
        canDeliver: canDeliver,
        filterSourceLinks: (text, message) =>
            sourceLinks?.filter(
              text,
              _resolveAllowlistRow(
                rows,
                message.channelType,
                groupId: message.groupJid,
                peerId: message.senderJid,
              ).reference,
            ) ??
            text,
      ),
      dispatcher:
          (
            sessionKey,
            message, {
            required ChannelType channelType,
            String? senderJid,
            String? senderDisplayName,
            String? groupJid,
            String? recipientId,
            String? threadId,
            List<ChannelAttachment> attachments = const [],
            List<ChannelMessage> originals = const [],
          }) async {
            final (:row, reference: admittingRow) = _resolveAllowlistRow(
              rows,
              channelType,
              groupId: groupJid,
              peerId: senderJid,
            );
            final sourceChannel = manager.channels.where((channel) => channel.type == channelType).firstOrNull;
            if (manager.isGroupRevoked(channelType, groupJid) ||
                (groupJid == null &&
                    sourceChannel != null &&
                    _dmAccess(sourceChannel)?.isAllowed(senderJid ?? '') == false)) {
              return 'The channel route is no longer available.';
            }
            final binding = bindingFor(row);
            if (!ChannelDevelopmentAdmission.allowsChat(row, binding)) {
              _log.warning(
                'Refused chat on ${admittingRow?.id ?? channelType.name}: no development grant or restricted agent',
              );
              return ChannelDevelopmentAdmission.useIsolatedChat;
            }
            final overrides = resolveChannelTurnOverrides(sessionKey: sessionKey, config: config, row: row);
            final provenance = TurnProvenance.channel(
              channelType: channelType,
              recipientId: recipientId,
              threadId: threadId,
              sessionKey: sessionKey,
              senderId: senderJid,
              admittingRow: admittingRow,
              requestId: originals.firstOrNull?.id,
              workBindingProof: row == null ? null : _agentBinder?.workBindingProof(binding),
            );
            final reply = await dispatchChannelTurn(
              sessions: sessions,
              messages: messages,
              turnManagerGetter: turnManagerGetter,
              sessionKey: sessionKey,
              message: message,
              channelType: channelType,
              senderJid: senderJid,
              senderDisplayName: senderDisplayName,
              groupJid: groupJid,
              provenance: provenance,
              model: overrides.model,
              effort: overrides.effort,
              binding: binding,
              admittingPolicy: row,
              resetService: _resetService,
              attachments: attachments,
              originals: originals,
            );
            if (admittingRow != null && currentRowFor(mcpCallerOrigin(provenance)) != row) return '';
            return sourceLinks?.filter(reply, admittingRow) ?? reply;
          },
    );
    return manager = ChannelManager(
      writer: _storage.writer,
      queue: messageQueue,
      persistHeld: claims == null
          ? null
          : (message, channel, key) async {
              final route = _queuedRoute(message, channel);
              if (route == null) return false;
              final (:origin, :binding, :scope, :grant) = route;
              if (message.attachments.isEmpty) return claims.hold(message, grant, const []);
              final dmRoute = collapsedDmRoute(key, origin.admittingRow, origin.recipientId);
              final session = await getOrCreateChannelSession(sessions, key, binding, dmRoute: dmRoute);
              final files = await stageChannelAttachments(
                messages,
                session.id,
                message.attachments,
                sender: message.senderJid,
                scope: scope,
                source: message.id,
              );
              return claims.hold(message, grant, files);
            },
      config: config.channels,
      liveScopeConfig: liveScopeConfig,
      groupConfigResolver: rows,
      taskBridge: taskBridge,
      isPaused: pauseController != null ? () => pauseController.isPaused : null,
      enqueueForPause: pauseController != null
          ? (msg, ch, sk) =>
                pauseController.enqueue(
                  msg,
                  ch,
                  sk,
                  maxPauseQueued: config.governance.rateLimits.perSender.maxPauseQueued,
                  isAdmin: config.governance.isAdmin,
                ) ==
                QueueResult.queued
          : null,
      pausedByName: pauseController != null ? () => pauseController.pausedBy ?? 'admin' : null,
    );
  }
}

DmAccessController? _dmAccess(Channel channel) => switch (channel) {
  GoogleChatChannel(:final dmAccess) => dmAccess,
  SlackChannel(:final dmAccess) => dmAccess,
  SignalChannel(:final dmAccess) => dmAccess,
  WhatsAppChannel(:final dmAccess) => dmAccess,
  _ => null,
};

bool _canDeliver(ChannelManager manager, String sessionKey, ChannelMessage message, Channel channel) => manager
    .canDeliver(sessionKey, message, channel, dmAllowed: _dmAccess(channel)?.isAllowed(message.senderJid) ?? true);

({GroupEntry? row, AllowlistRowRef? reference}) _resolveAllowlistRow(
  GroupConfigResolver rows,
  ChannelType channelType, {
  String? groupId,
  String? peerId,
}) {
  final row = rows.resolveRow(channelType, groupId: groupId, peerId: peerId);
  final kind = groupId == null ? AllowlistKind.dm : AllowlistKind.group;
  return (row: row, reference: row == null ? null : AllowlistRowRef(channelType, kind, row.id));
}

/// Dispatches the shared human-facing channel turn path.
///
/// With a [binding] the session is created pinned to the agent's provider and
/// execution policy and the turn runs under the agent's name with the persona
/// as its behaviour – the logical-agent recipe, minus `systemPromptOverride`.
/// [model] and [effort] arrive resolved through the channel chain and win over
/// the agent's own. The getter is the runtime [TurnManager] because
/// `behaviorOverride` is a runtime type that `dartclaw_core`'s interface
/// cannot carry.
Future<String> dispatchChannelTurn({
  required SessionService sessions,
  required MessageService messages,
  required TurnManager Function() turnManagerGetter,
  required String sessionKey,
  required String message,
  required ChannelType channelType,
  String? senderJid,
  String? senderDisplayName,
  String? groupJid,
  required TurnProvenance provenance,
  String? model,
  String? effort,
  ChannelAgentBinding? binding,
  GroupEntry? admittingPolicy,
  SessionResetService? resetService,
  List<ChannelAttachment> attachments = const [],
  List<ChannelMessage> originals = const [],
}) async {
  final turns = turnManagerGetter();
  final replayScope = channelReplayScope(
    provenance.admittingRow,
    admittingPolicy,
    mode: binding?.policy.mode,
    profile: binding?.policy.containerProfile,
  );
  Future<({String sessionId, String turnId})> admit() async {
    final dmRoute = collapsedDmRoute(sessionKey, provenance.admittingRow, provenance.recipientId);
    final session = await getOrCreateChannelSession(sessions, sessionKey, binding, dmRoute: dmRoute);
    final (attachments: staged, :sources) = await stageChannelSources(
      messages,
      session.id,
      originals,
      attachments,
      sender: provenance.senderId,
      scope: replayScope,
    );
    final metadata = channelMessageMetadata(provenance.senderId, senderDisplayName, staged, channelSources: sources);
    final origin = (channel: channelType.name, contact: null, group: groupJid != null);
    final reserved = messages.conversations == null
        ? null
        : await _untilAdmitted(
            turns,
            () =>
                binding?.reserveTurn(
                  turns,
                  session.id,
                  model: model,
                  effort: effort,
                  origin: origin,
                  provenance: provenance,
                ) ??
                turns.reserveTurn(
                  session.id,
                  isHumanInput: true,
                  model: model,
                  effort: effort,
                  promptScope: PromptScope.primary,
                  origin: origin,
                  provenance: provenance,
                ),
          );
    final List<Map<String, dynamic>> messagesList;
    try {
      final persisted = await TurnCompletion.admit(
        messages,
        sessionId: session.id,
        turnId: reserved,
        content: message,
        metadata: metadata,
        submissionId: provenance.requestId,
        channelInputs: originals,
        replayScope: replayScope,
      );

      if (session.title == null && senderJid != null) {
        await sessions.updateTitle(session.id, channelSessionTitle(channelType, senderJid));
      }

      messagesList = [await channelTurnEntry(messages, active: persisted, staged: staged, replayScope: replayScope)];
    } on Object {
      if (reserved != null) turns.releaseTurn(session.id, reserved);
      rethrow;
    }

    final turnId = reserved == null
        ? await _untilAdmitted(
            turns,
            () =>
                binding?.startTurn(
                  turns,
                  session.id,
                  messagesList,
                  source: 'channel',
                  model: model,
                  effort: effort,
                  origin: origin,
                  provenance: provenance,
                ) ??
                turns.startTurn(
                  session.id,
                  messagesList,
                  source: 'channel',
                  isHumanInput: true,
                  model: model,
                  effort: effort,
                  promptScope: PromptScope.primary,
                  origin: origin,
                  provenance: provenance,
                ),
          )
        : executeReservedTurn(
            turns,
            session.id,
            reserved,
            messagesList,
            source: 'channel',
            agentName: binding?.definition.id ?? 'main',
          );
    return (sessionId: session.id, turnId: turnId);
  }

  final (:sessionId, :turnId) = await (resetService?.admitChannel(sessionKey, admit) ?? admit());
  final outcome = await turns.waitForOutcome(sessionId, turnId);
  return outcome.responseText ?? '';
}

/// Runs [start], waiting for a free slot whenever the global turn cap rejects it.
///
/// Retry only the start or reservation so a capacity wait never repeats a
/// message write. Same-session busy and every other failure propagate.
Future<String> _untilAdmitted(TurnManager turns, Future<String> Function() start) async {
  while (true) {
    try {
      return await start();
    } on BusyTurnException catch (busy) {
      if (busy.isSameSession) rethrow;
      await turns.whenAdmissionCapacityAvailable();
    }
  }
}
