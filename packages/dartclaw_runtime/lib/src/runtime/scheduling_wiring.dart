import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_slack/dartclaw_slack.dart' show SlackConfig, SlackHistoryFeed;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import '../config/runtime_toggle_applier.dart';
import '../config/scheduling_jobs_applier.dart';
import '../conversation/inbox_service.dart';
import '../memory/memory_prune_service.dart';
import '../scheduling/dreaming_job.dart';
import 'channel_wiring.dart';
import 'security_wiring.dart';
import 'storage_wiring.dart';

const _interruptedFireError = 'The server stopped before the fire finished.';

/// Constructs and exposes scheduling-layer services.
///
/// Owns scheduled job list, memory pruner, session maintenance, scheduled task
/// runner, workspace git sync, delivery service, and the schedule service.
///
/// The heartbeat and workspace git sync are built-in [ScheduledJob]s here, both
/// always registered and started paused when their config key is off, so the
/// `live`-tier toggles reach them from either boot state. Under container
/// isolation the git sync is not built at all, because agents can write the
/// workspace repository it would run host Git in.
///
/// Also owns the [displayJobs] and [systemJobNames] lists consumed by the
/// scheduling UI, and the [configChangeSubscriber] that reacts to live config
/// changes at runtime.
class SchedulingWiring {
  new({
    required this.config,
    required EventBus eventBus,
    required StorageWiring storage,
    required ChannelWiring channel,
    required SecurityWiring security,
    required SseBroadcast sseBroadcast,
    required MemoryHandlers memoryHandlers,
    Map<String, MemoryHandlers> memoryHandlersByPrincipal = const {},
    required CredentialHealthMonitor credentialHealth,
    required MessageRedactor messageRedactor,
    BehaviorFileService? behavior,
    ConfigNotifier? configNotifier,
    bool Function()? hasFilteredReader,
  }) : _eventBus = eventBus,
       _storage = storage,
       _channel = channel,
       _security = security,
       _sseBroadcast = sseBroadcast,
       _memoryHandlers = memoryHandlers,
       _memoryHandlersByPrincipal = memoryHandlersByPrincipal,
       _credentialHealth = credentialHealth,
       _messageRedactor = messageRedactor,
       _behavior = behavior,
       _configNotifier = configNotifier,
       _hasFilteredReader = hasFilteredReader;

  final DartclawConfig config;
  final EventBus _eventBus;
  final StorageWiring _storage;
  final ChannelWiring _channel;
  final SecurityWiring _security;
  final SseBroadcast _sseBroadcast;
  final MemoryHandlers _memoryHandlers;
  final Map<String, MemoryHandlers> _memoryHandlersByPrincipal;
  final CredentialHealthMonitor _credentialHealth;
  final MessageRedactor _messageRedactor;
  final BehaviorFileService? _behavior;
  final ConfigNotifier? _configNotifier;
  final bool Function()? _hasFilteredReader;

  static final _log = Logger('SchedulingWiring');

  ScheduleService? _scheduleService;
  WorkspaceGitSync? _gitSync;
  MemoryPruner? _memoryPruner;
  MemoryStatusService? _memoryStatusService;
  late RuntimeConfig _runtimeConfig;
  late ConfigChangeSubscriber _configChangeSubscriber;
  late List<Map<String, dynamic>> _displayJobs;
  late List<String> _systemJobNames;
  ChannelManager? _fallbackDeliveryChannelManager;
  late SchedulingJobsApplier _jobsApplier;
  late List<ScheduledJob> _scheduledJobs;
  late Map<String, String> _missed;
  late final DeliveryService _deliveryService;
  late final PendingScheduleChangeStore _pendingScheduleChanges;
  late final ConversationInboxService _inboxService;

  /// The single writer of per-provider credential health. Detecting paths other
  /// than the scheduled probe report through this instance rather than firing
  /// their own event.
  CredentialHealthMonitor get credentialHealth => _credentialHealth;

  ScheduleService? get scheduleService => _scheduleService;

  /// Loads a written `scheduling.jobs` list into [scheduleService].
  ///
  /// Handed to every construction site of `ScheduleMutationService`, which
  /// awaits it after each commit — that is what makes a job written through the
  /// tool, the API or the page run without a restart.
  Future<void> Function() get applyJobs => _jobsApplier.apply;

  /// The one store for `schedule_upsert` writes parked under
  /// `scheduling.mutation.approval: operator`.
  ///
  /// Handed to the two seam construction sites that touch it — the MCP tool
  /// site parks into it, the scheduling page settles from it. The jobs API
  /// site takes neither it nor a mode: it never parks.
  PendingScheduleChangeStore get pendingScheduleChanges => _pendingScheduleChanges;

  /// The single owner of DM-target resolution for host-originated sends.
  ///
  /// Exposed so `attach_media` reuses announce delivery's target resolution
  /// rather than deriving its own set of recipients. Always present once
  /// [wire] has run — it is constructed independently of whether any job was
  /// registered, so a tool that needs it never has to be conditionally omitted.
  DeliveryService get deliveryService => _deliveryService;
  ConversationInboxService get inboxService => _inboxService;
  WorkspaceGitSync? get gitSync => _gitSync;
  MemoryPruner? get memoryPruner => _memoryPruner;
  MemoryStatusService? get memoryStatusService => _memoryStatusService;
  RuntimeConfig get runtimeConfig => _runtimeConfig;
  ConfigChangeSubscriber get configChangeSubscriber => _configChangeSubscriber;

  /// Config-declared one-time jobs whose instant had already passed at boot.
  ///
  /// Their `scheduling.jobs` entries are stale: nothing will ever run them, so
  /// the composition root drops them instead of warning at every start.
  List<String> get missedOneTimeJobIds => _missed.keys.toList();

  List<Map<String, dynamic>> get displayJobs => _displayJobs;
  List<String> get systemJobNames => _systemJobNames;

  /// Wires scheduling services.
  Future<void> wire({
    required TurnManager turns,
    required ContextMonitor contextMonitor,
    required ExecutionPolicyResolver policyResolver,
    required ConfigWriter configWriter,
    required ProjectService projects,
  }) async {
    // Scheduled prompts, heartbeat, and knowledge extraction carry neither
    // logical-agent identity nor a task execution declaration, so they take the deployment
    // default.
    final backgroundPolicy = policyResolver.deploymentDefault;
    final journalCron = validateMemoryJournalConfig(config);
    final curationCron = validateMemoryCurationConfig(config);
    final dreamingCron = validateDreamingConfig(config);
    final sessions = _storage.sessions;
    final taskService = _storage.taskService;
    final kvService = _storage.kvService;
    final memoryIndex = _storage.memoryIndex;

    _inboxService = ConversationInboxService(
      sessions: sessions,
      messages: _storage.messages,
      mutations: _channel.sessionMutations,
      updates: _sseBroadcast,
      projects: projects,
      isSessionRunning: turns.isActive,
      autoSettleIdleDays: config.sessions.autoSettleIdleDays,
    );
    _storage.messages.registerObserver(_inboxService);
    _inboxService.subscribeToTaskCompletion(_eventBus, taskService);

    // Mutable display list for scheduling UI. Starts as a copy of raw config
    // maps, excluding task-type entries (those appear in scheduledTasks section).
    _displayJobs = config.scheduling.jobs
        .where((j) => (j['type'] as String?) != 'task')
        .map((j) => Map<String, dynamic>.of(j))
        .toList();
    _systemJobNames = <String>[heartbeatJobId, dreamingJobId];

    // Config-declared jobs come from the one composer the live applier also
    // uses, so a boot load and a live application cannot answer differently.
    final fires = kvService.backend == null ? null : ScheduleFires(kvService.backend!);
    final pending = await ScheduleService.pendingDefinitions(fires);
    final composed = composeConfigJobs(
      config.scheduling,
      outstandingDefinitions: pending,
      taskService: taskService,
      credentials: config.credentials,
      dataDir: config.server.dataDir,
    );
    _missed = composed.missedOnce;
    _scheduledJobs = [...composed.jobs];

    if (journalCron != null) {
      for (final context in _storage.memoryContexts.where((context) => context.allowsWrite)) {
        final id = workspaceMemoryJobId(MemoryJournal.jobId, context.workspace);
        _scheduledJobs.add(
          MemoryJournal.buildJob(
            id: id,
            schedule: journalCron,
            corpus: context.corpus,
            maxIndexBytes: config.memory.maxBytes,
            workspace: context.workspace,
          ),
        );
        _displayJobs.add({
          'name': id,
          'schedule': config.memory.journalSchedule,
          'delivery': 'none',
          'status': 'active',
          'runnable': true,
        });
        _systemJobNames.add(id);
        _log.info('$id scheduled (${config.memory.journalSchedule})');
      }
    }

    if (curationCron != null) {
      for (final context in _storage.memoryContexts.where((context) => context.allowsWrite)) {
        final id = workspaceMemoryJobId(memoryCurationJobId, context.workspace);
        final handlers = context.workspace == null ? _memoryHandlers : _memoryHandlersByPrincipal[context.principal];
        if (handlers == null) continue;
        _scheduledJobs.add(
          buildMemoryCurationJob(
            cronExpression: curationCron,
            corpus: context.corpus,
            applyService: handlers.applyService,
            maxIndexBytes: config.memory.maxBytes,
            jobId: id,
            workspace: context.workspace,
          ),
        );
        _displayJobs.add({
          'name': id,
          'schedule': config.memory.curationSchedule,
          'delivery': 'none',
          'status': 'active',
          'runnable': true,
        });
        _systemJobNames.add(id);
        _log.info('$id scheduled (${config.memory.curationSchedule})');
      }
    }

    if (dreamingCron != null) {
      final dreaming = DreamingJob(sessions, _channel.sessionFindings, turns, _channel.findingsProvenance, kvService);
      _scheduledJobs.add(
        ScheduledJob(
          id: dreamingJobId,
          scheduleType: ScheduleType.cron,
          cronExpression: dreamingCron,
          auditedFire: dreaming.run,
        ),
      );
      _displayJobs.add({'name': dreamingJobId, 'schedule': dreamingCron.expression, 'status': 'active'});
    }

    // Register memory pruner as a built-in scheduled job.
    if (config.memory.pruningEnabled) {
      final pruner = _memoryPruner = MemoryPruner(
        corpusService: _storage.memoryCorpus,
        memoryIndex: memoryIndex,
        archiveAfterDays: config.memory.archiveAfterDays,
      );
      final pruning = MemoryPruneService(pruner: pruner, kvService: kvService);
      _scheduledJobs.add(
        ScheduledJob(
          id: 'memory-pruner',
          scheduleType: ScheduleType.cron,
          cronExpression: CronExpression.parse(config.memory.pruningSchedule),
          onExecute: () async {
            final result = (await pruning.prune())!;
            final msg =
                '${result.entriesArchived} archived, '
                '${result.duplicatesRemoved} deduped, '
                '${result.entriesRemaining} remaining (${result.finalSizeBytes}B)';
            Logger('MemoryPruner').info(msg);
            return msg;
          },
        ),
      );
      _displayJobs.add({
        'name': 'memory-pruner',
        'schedule': config.memory.pruningSchedule,
        'delivery': 'none',
        'status': 'active',
      });
      _systemJobNames.add('memory-pruner');
      _log.info(
        'Memory pruner scheduled (${config.memory.pruningSchedule}, '
        'archive after ${config.memory.archiveAfterDays}d)',
      );
    }

    // Register credential health as a built-in scheduled job, and probe once
    // here so a serve started with an already-degraded credential reports it
    // immediately instead of an hour later.
    final credentialHealthJob = buildCredentialHealthJob(_credentialHealth);
    _scheduledJobs.add(credentialHealthJob.job);
    _displayJobs.add(credentialHealthJob.displayJob);
    _systemJobNames.add(credentialHealthJob.job.id);
    _log.info('Credential health scheduled (every $credentialHealthIntervalMinutes minutes)');
    _log.info('Credential health: ${_credentialHealth.probe()}');

    final wiki = WikiPageStore(workspaceDir: config.workspaceDir);
    final inboxConfig = config.knowledge.inbox;
    if (inboxConfig.enabled) {
      final knowledgeInbox = KnowledgeInboxService(
        workspaceDir: config.workspaceDir,
        onMemoryObserve: _memoryHandlers.observe,
        wiki: wiki,
        turns: turns,
        sessions: sessions,
        kg: _storage.kg,
        evidence: _storage.evidence,
        imports: switch (kvService.backend) {
          final PostgresBackend backend => KnowledgeImports(backend, _storage.memoryCorpus, wiki),
          _ => null,
        },
        maxBytes: inboxConfig.maxBytes,
        retryAttempts: inboxConfig.retryAttempts,
        processedRetentionDays: inboxConfig.processedRetentionDays,
        defaultDomains: inboxConfig.domains,
        effort: inboxConfig.effort,
        workerProviderId: config.agent.provider,
        workerPolicy: backgroundPolicy,
      );
      _scheduledJobs.add(
        knowledgeInbox.scheduledJob(
          intervalMinutes: inboxConfig.intervalMinutes,
          deliveryMode: _knowledgeDeliveryMode(inboxConfig.deliveryMode),
        ),
      );
      _displayJobs.add({
        'name': 'knowledge-inbox',
        'schedule': 'every ${inboxConfig.intervalMinutes} minutes',
        'delivery': inboxConfig.deliveryMode,
        'status': 'active',
      });
      _systemJobNames.add('knowledge-inbox');
    }

    final slackConfig = resolveChannelConfig<SlackConfig>(config, ChannelType.slack);
    final historyFeed = slackConfig.historyFeed;
    if (historyFeed.enabled) {
      const id = SlackHistoryFeed.jobId;
      final slack = _channel.slackChannel;
      if (slack == null) {
        _log.warning('$id is enabled but the Slack channel could not be initialized.');
      } else {
        final feed = SlackHistoryFeed(
          api: slack.api,
          kv: kvService,
          inbox: Directory(p.join(config.workspaceDir, 'inbox')),
          config: slackConfig,
        );
        _scheduledJobs.add(
          ScheduledJob(
            id: id,
            scheduleType: ScheduleType.interval,
            intervalMinutes: historyFeed.intervalMinutes,
            onExecute: feed.runOnce,
          ),
        );
        _displayJobs.add({
          'name': id,
          'schedule': 'every ${historyFeed.intervalMinutes} minutes',
          'delivery': 'none',
          'status': 'active',
        });
        _systemJobNames.add(id);
      }
    }

    final wikiLintConfig = config.knowledge.wikiLint;
    if (wikiLintConfig.enabled) {
      _scheduledJobs.add(
        ScheduledJob(
          id: 'knowledge-wiki-lint',
          scheduleType: ScheduleType.interval,
          intervalMinutes: wikiLintConfig.intervalMinutes,
          deliveryMode: _knowledgeDeliveryMode(wikiLintConfig.deliveryMode),
          onExecute: () async => (await lintWikiPages(
            wiki,
            kg: _storage.kg,
            reportUnlabelled: _hasFilteredReader?.call() ?? false,
          )).summary(),
        ),
      );
      _displayJobs.add({
        'name': 'knowledge-wiki-lint',
        'schedule': 'every ${wikiLintConfig.intervalMinutes} minutes',
        'delivery': wikiLintConfig.deliveryMode,
        'status': 'active',
      });
      _systemJobNames.add('knowledge-wiki-lint');
    }
    if (inboxConfig.enabled || wikiLintConfig.enabled) {
      _log.info('Knowledge inbox/wiki jobs scheduled');
    }

    // Register session maintenance as a built-in scheduled job.
    final maintSchedule = config.sessions.maintenanceConfig.schedule;
    if (maintSchedule.isNotEmpty && maintSchedule != 'disabled') {
      try {
        final cronExpr = CronExpression.parse(maintSchedule);
        final channelManager = _channel.channelManager;
        final auditLogger = _security.auditLogger;
        _scheduledJobs.add(
          ScheduledJob(
            id: 'session-maintenance',
            scheduleType: ScheduleType.cron,
            cronExpression: cronExpr,
            onExecute: () async {
              // Protect ALL channel-type sessions when any channel is active.
              final channelSessions = await sessions.listSessions(type: SessionType.channel);
              final activeChannelKeys = <String>{};
              if (channelManager != null && channelManager.channels.isNotEmpty) {
                for (final s in channelSessions) {
                  if (s.channelKey != null) {
                    activeChannelKeys.add(s.channelKey!);
                  }
                }
              }

              final maintenance = SessionMaintenanceService(
                sessions: sessions,
                config: config.sessions.maintenanceConfig,
                activeChannelKeys: activeChannelKeys,
                activeJobIds: const {},
                scheduler: _scheduleService,
                isSessionActive: turns.isActive,
                taskService: taskService,
                backend: _storage.hostedTaskBackend,
                artifactRetentionDays: config.tasks.artifactRetentionDays,
                dataDir: config.server.dataDir,
                inbox: _inboxService,
              );
              final report = await maintenance.run();
              _log.info('Maintenance complete: ${report.sessionsArchived} archived, ${report.sessionsDeleted} deleted');
              for (final line in report.inventory) {
                _log.info(line);
              }
              for (final w in report.warnings) {
                _log.warning('Maintenance warning: $w');
              }
              String? auditResult;
              if (config.security.guardAuditMaxRetentionDays > 0) {
                final deletedAuditFiles = await auditLogger.cleanOldFiles(config.security.guardAuditMaxRetentionDays);
                auditResult = 'Audit cleanup: $deletedAuditFiles old files deleted';
                _log.info(auditResult);
              }
              return [
                'archived=${report.sessionsArchived} deleted=${report.sessionsDeleted} artifacts removed=${report.actions.where((a) => a.reason == 'artifact_retention' && a.applied).length}',
                ...report.inventory,
                ?auditResult,
                ...report.warnings,
              ].join('\n');
            },
          ),
        );
        _displayJobs.add({
          'name': 'session-maintenance',
          'schedule': maintSchedule,
          'delivery': 'none',
          'status': 'active',
        });
        _systemJobNames.add('session-maintenance');
        _log.info('Session maintenance scheduled ($maintSchedule)');
      } on FormatException catch (e) {
        _log.warning('Invalid maintenance schedule "$maintSchedule": $e — maintenance disabled');
      }
    }

    // Heartbeat and workspace git sync are always registered so their live
    // toggles work from a boot-disabled start; both start paused when off.
    // The one exception: under container isolation the git sync is never built.
    // Containers mount the whole workspace read-write, so its `.git` (hooks,
    // config, push URL) and any worktree gitlink in it belong to the agents,
    // and host Git run there would execute what they planted. No option set on
    // the command line can fix that while the agent owns the repository config.
    _scheduledJobs.add(
      buildHeartbeatJob(workspaceDir: config.workspaceDir, intervalMinutes: config.scheduling.heartbeatIntervalMinutes),
    );

    final gs = WorkspaceGitSync(workspaceDir: config.workspaceDir, pushEnabled: config.workspace.gitSyncPushEnabled);
    if (_security.containersEnabled) {
      _log.warning(
        'Workspace git sync is disabled under container isolation: agents can write the workspace '
        'repository, so host Git there would run their hooks and config',
      );
    } else if (await gs.isGitAvailable()) {
      if (config.workspace.gitSyncEnabled) await gs.initIfNeeded();
      _gitSync = gs;
      final gitSyncJob = buildWorkspaceGitSyncJob(
        gs,
        intervalMinutes: config.workspace.gitSyncIntervalMinutes,
        enabled: config.workspace.gitSyncEnabled,
      );
      _scheduledJobs.add(gitSyncJob.job);
      _displayJobs.add(gitSyncJob.displayJob);
      _systemJobNames.add(gitSyncJob.job.id);
      _log.info(
        'Workspace git sync scheduled (every ${config.workspace.gitSyncIntervalMinutes} minutes, '
        '${config.workspace.gitSyncEnabled ? 'enabled' : 'paused'})',
      );
    }

    final channelManager = _channel.channelManager;
    final deliveryChannelManager =
        channelManager ??
        (_fallbackDeliveryChannelManager = ChannelManager(
          queue: MessageQueue(
            dispatcher: (
              sessionKey,
              message, {
              required channelType,
              senderJid,
              senderDisplayName,
              groupJid,
              recipientId,
              threadId,
              attachments = const [],
              originals = const [],
            }) async => '',
          ),
          config: const ChannelConfig.defaults(),
        ));
    final deliveryService = DeliveryService(
      channelManager: deliveryChannelManager,
      sseBroadcast: _sseBroadcast,
      sessions: sessions,
      messages: _storage.messages,
      memoryFile: _storage.memoryFile,
      redactor: _messageRedactor,
      resetSessionContinuity: turns.resetSessionContinuity,
    );
    _deliveryService = deliveryService;

    // The applier-less seam instance behind every write this wiring performs
    // itself: both persist an unload the runtime has already carried out, so
    // re-applying the list they write would loop.
    final jobsStore = ScheduleMutationService(writer: configWriter);

    final pendingChanges = PendingScheduleChangeStore(
      File(p.join(config.server.dataDir, 'pending-schedule-changes.json')),
    );
    await pendingChanges.load();
    _pendingScheduleChanges = pendingChanges;
    if (pendingChanges.values.isNotEmpty) {
      _log.info('${pendingChanges.values.length} scheduling change(s) awaiting operator approval');
    }

    await fires?.reconcile();
    final promptJobRuns = _storage.promptJobRuns;
    // Only the serving path composes this wiring, under the PostgreSQL serving interlock, so a record still
    // `running` belongs to a fire a stopped server never finished.
    if (promptJobRuns != null) {
      final interrupted = await promptJobRuns.failInterrupted(error: _interruptedFireError);
      if (interrupted > 0) _log.warning('$interrupted prompt-job run(s) were cut off by a server stop; marked failed');
    }

    // Constructed unconditionally: heartbeat and credential health are always
    // registered, and a live write must reach a scheduler that already exists.
    final scheduleService = _scheduleService = ScheduleService(
      writer: _storage.writer,
      fires: fires,
      outstandingDefinitions: pending,
      turns: turns,
      sessions: sessions,
      jobs: _scheduledJobs,
      delivery: deliveryService,
      eventBus: _eventBus,
      workerProviderId: config.agent.provider,
      workerPolicy: backgroundPolicy,
      onOneTimeComplete: jobsStore.removeSpent,
      runRecords: promptJobRuns,
      reservedJobIds: const {dreamingJobId},
    );
    await scheduleService.removeSpentJobs();
    if (!config.scheduling.heartbeatEnabled) scheduleService.pauseJob(heartbeatJobId);
    if (_gitSync != null && !config.workspace.gitSyncEnabled) {
      scheduleService.pauseJob(workspaceGitSyncJobId);
    }
    _log.info(
      'Heartbeat scheduled (every ${config.scheduling.heartbeatIntervalMinutes} minutes, '
      '${config.scheduling.heartbeatEnabled ? 'enabled' : 'paused'})',
    );

    _jobsApplier = SchedulingJobsApplier(
      configPath: configWriter.configPath,
      jobs: jobsStore,
      scheduleService: () => _scheduleService,
      taskService: taskService,
    );
    // A one-time entry whose instant passed while the server was down is stale:
    // nothing will run it, so it goes now rather than warning at every start.
    if (_missed.isNotEmpty) await jobsStore.removeJobs(_missed);

    // Memory status service — gathers metrics for the dashboard API.
    _memoryStatusService = MemoryStatusService(
      workspaceDir: config.workspaceDir,
      config: config,
      kvService: kvService,
      searchIndexCounter: (role) => _storage.memoryIndex.count(userId: 'owner', metadata: {'role': role}),
      indexHealthReader: () async {
        final manifest = await _storage.memoryCorpus.manifest();
        return _storage.indexHealth.read(
          canonicalRevision: manifest.collectionRevision,
          canonicalFingerprint: manifest.fingerprint,
        );
      },
      corpusStatusReader: _storage.memoryCorpus.statusSnapshot,
      promptMemoryStatusReader: _behavior?.promptMemoryProjection,
      memoryMissingVectorCount: _storage.memoryMissingVectorCount,
      conversationMissingVectorCount: _storage.conversationMissingVectorCount,
      retrievalCurrent: _storage.retrievalCurrent,
      wikiSourceCounter: () async {
        final scan = await WikiSearchSource(workspaceDir: config.workspaceDir).listScan();
        return scan.degraded ? null : scan.results.length;
      },
      scheduleService: _scheduleService,
    );

    // Runtime config + config change subscriber.
    _runtimeConfig = RuntimeConfig(
      heartbeatEnabled: config.scheduling.heartbeatEnabled,
      gitSyncEnabled: config.workspace.gitSyncEnabled,
      gitSyncPushEnabled: config.workspace.gitSyncPushEnabled,
    );

    // The reload reaches WorkspaceGitSync through the toggle applier, never
    // directly: the applier is the one writer of pushEnabled and of the
    // RuntimeConfig field the runtime endpoint reports.
    if (_configNotifier != null && _gitSync != null) {
      _configNotifier.register(
        WorkspaceGitSyncReconfigurer(
          RuntimeToggleApplier(runtimeConfig: _runtimeConfig, scheduleService: _scheduleService, gitSync: _gitSync),
        ),
      );
    }
    _configChangeSubscriber = ConfigChangeSubscriber(
      runtimeConfig: _runtimeConfig,
      scheduleService: _scheduleService,
      gitSync: _gitSync,
      contextMonitor: contextMonitor,
    );
    _configChangeSubscriber.subscribe(_eventBus);
  }

  Future<void> dispose() async {
    await _fallbackDeliveryChannelManager?.dispose();
  }
}

/// Probe interval for the built-in credential-health job.
///
/// Well below the Codex refresh-token lifetime and inside both per-provider
/// warning windows, so a state change is surfaced within an hour of becoming
/// true.
const credentialHealthIntervalMinutes = 60;

/// Derives protected routes from configuration without composing callbacks or arming timers.
Set<String> configuredCronJobs(DartclawConfig config) {
  final policy = ManagedMemoryPolicy(config);
  final bindings = <AgentWorkspace?>[
    null,
    for (final def in config.agent.definitions)
      if (def.workspace != null && def.workspaceConfigurationError == null && policy.allowsWrite(def)) def.workspace,
  ];
  return <String>{
    for (final raw in config.scheduling.jobs)
      if (SchedulingConfig.configuredJobId(raw) case final String id) id,
    for (final job in config.scheduling.taskDefinitions)
      if (job.enabled) ScheduledTaskRunner.jobIdForDefinition(job.id),
    for (final workspace in bindings)
      for (final base in [
        if (config.memory.journalEnabled) MemoryJournal.jobId,
        if (config.memory.curationEnabled) memoryCurationJobId,
      ])
        ScheduledJob.effectiveJobId(workspaceMemoryJobId(base, workspace), workspace),
    'credential-health',
    heartbeatJobId,
    workspaceGitSyncJobId,
    if (config.memory.pruningEnabled) 'memory-pruner',
    if (config.sessions.maintenanceConfig.schedule.isNotEmpty &&
        config.sessions.maintenanceConfig.schedule != 'disabled')
      'session-maintenance',
  };
}

/// Builds the built-in `credential-health` job and its scheduling-UI row.
({ScheduledJob job, Map<String, dynamic> displayJob}) buildCredentialHealthJob(CredentialHealthMonitor monitor) {
  return (
    job: ScheduledJob(
      id: 'credential-health',
      scheduleType: ScheduleType.interval,
      intervalMinutes: credentialHealthIntervalMinutes,
      onExecute: () async => monitor.probe(),
    ),
    displayJob: {
      'name': 'credential-health',
      'schedule': 'every $credentialHealthIntervalMinutes minutes',
      'delivery': 'none',
      'status': 'active',
    },
  );
}

CronExpression? validateMemoryJournalConfig(DartclawConfig config) => _validateBuiltInMemoryJob(
  config,
  enabled: config.memory.journalEnabled,
  jobId: MemoryJournal.jobId,
  configKey: 'memory.journal',
  schedule: config.memory.journalSchedule,
);

CronExpression? validateDreamingConfig(DartclawConfig config) {
  final cron = _validateBuiltInMemoryJob(
    config,
    enabled: true,
    jobId: dreamingJobId,
    configKey: 'memory.dreaming',
    schedule: dreamingSchedule,
  );
  return config.memory.dreamingEnabled ? cron : null;
}

CronExpression? validateMemoryCurationConfig(DartclawConfig config) => _validateBuiltInMemoryJob(
  config,
  enabled: config.memory.curationEnabled,
  jobId: memoryCurationJobId,
  configKey: 'memory.curation',
  schedule: config.memory.curationSchedule,
);

CronExpression? _validateBuiltInMemoryJob(
  DartclawConfig config, {
  required bool enabled,
  required String jobId,
  required String configKey,
  required String schedule,
}) {
  if (!enabled) return null;
  if (config.scheduling.jobs.any((job) => SchedulingConfig.configuredJobId(job) == jobId)) {
    throw FormatException('Duplicate scheduled job ID "$jobId": $configKey built-in conflicts with scheduling.jobs');
  }
  return CronExpression.parse(schedule);
}

DeliveryMode _knowledgeDeliveryMode(String value) => switch (value) {
  'announce' => DeliveryMode.announce,
  'webhook' => DeliveryMode.webhook,
  _ => DeliveryMode.none,
};
