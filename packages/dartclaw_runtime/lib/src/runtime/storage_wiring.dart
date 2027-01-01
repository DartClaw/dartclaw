import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_search/dartclaw_search.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        DatabaseWorkflowRunRepository,
        WorkflowEffects,
        FileWorkflowRunRepository,
        WorkflowRunRepository,
        WorkflowStepExecutionRepository;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

/// How [StorageWiring.memoryContextForCaller] matches a caller to the session it names.
///
/// `ordinary` must match the session's pinned workspace. `scheduled` is a host-fired job turn on a session the host
/// pinned for that job, so no agent match applies. `deployment` is the deployment credential with no session, which
/// is the owner.
enum MemoryCallerKind { ordinary, scheduled, deployment }

enum MemoryAccess { read, write }

final class MemoryAccessRefused extends StateError {
  new(super.message);
}

typedef SearchIndexFactory = FullTextIndex Function(
  DatabaseBackend backend,
  PostgresFtsTable table, {
  required bool withinTransaction,
});

/// The id of a per-workspace memory job ([MemoryJournal.jobId], `memoryCurationJobId`): [baseId] for the owner,
/// `<baseId>:<agent>` for an agent's pinned [workspace].
String workspaceMemoryJobId(String baseId, AgentWorkspace? workspace) =>
    workspace == null ? baseId : '$baseId:${workspace.agentId}';

/// Canonical and derived memory services bound to one storage principal.
final class WorkspaceMemoryContext {
  const new({
    required this.workspace,
    required this.principal,
    required this.directory,
    required this.corpus,
    required this.manifest,
    required this.health,
    required this.file,
    required this.allowsRead,
    required this.allowsWrite,
  });

  final AgentWorkspace? workspace;
  final String principal;
  final String directory;
  final MemoryCorpusService corpus;
  final MemoryCorpusManifest manifest;
  final IndexHealthStore health;
  final MemoryFileService file;
  final bool allowsRead;
  final bool allowsWrite;
}

/// Constructs and exposes storage-layer services.
///
/// Owns shared persistence plus the personal-memory storage that connected
/// server composition enables.
/// Calls [exitFn] on fatal database open failures.
class StorageWiring {
  new({
    required this.config,
    required EventBus eventBus,
    DatabaseBackendFactory? taskBackendFactory,
    SearchIndexFactory? searchIndexFactory,
    TemporalKnowledgeGraphService Function(DatabaseBackend)? knowledgeGraphFactory,
    TaskRepository Function(DatabaseBackend)? taskRepositoryFactory,
    WorkflowRunRepository Function(DatabaseBackend)? workflowRunRepositoryFactory,
    AgentExecutionRepository Function(DatabaseBackend)? agentExecutionRepositoryFactory,
    WorkflowStepExecutionRepository Function(DatabaseBackend)? workflowStepExecutionRepositoryFactory,
    ExecutionRepositoryTransactor Function(DatabaseBackend)? executionRepositoryTransactorFactory,
    ReviewFeedbackRepository Function(DatabaseBackend)? reviewFeedbackRepositoryFactory,
    EmbeddingProvider Function()? embeddingProviderFactory,
    required ExitFn exitFn,
    this.personalMemoryEnabled = true,
    this.serving = false,
    CanonicalIndexReconciler? indexReconciler,
    CredentialRegistry? credentialRegistry,
    GuardAuditLogger? auditLogger,
    String? Function(RunOrigin origin)? workRefusal,
  }) : _eventBus = eventBus,
       _taskBackendFactory = taskBackendFactory,
       _searchIndexFactory = searchIndexFactory,
       _knowledgeGraphFactory = knowledgeGraphFactory,
       _taskRepositoryFactory = taskRepositoryFactory,
       _workflowRunRepositoryFactory = workflowRunRepositoryFactory,
       _agentExecutionRepositoryFactory = agentExecutionRepositoryFactory,
       _workflowStepExecutionRepositoryFactory = workflowStepExecutionRepositoryFactory,
       _executionRepositoryTransactorFactory = executionRepositoryTransactorFactory,
       _reviewFeedbackRepositoryFactory = reviewFeedbackRepositoryFactory,
       _embeddingProviderFactory = embeddingProviderFactory,
       _exitFn = exitFn,
       _injectedIndexReconciler = indexReconciler,
       _credentialRegistry = credentialRegistry ?? CredentialRegistry(credentials: config.credentials),
       _auditLogger = auditLogger,
       _workRefusal = workRefusal;

  final DartclawConfig config;
  final EventBus _eventBus;
  final DatabaseBackendFactory? _taskBackendFactory;
  final SearchIndexFactory? _searchIndexFactory;
  final TemporalKnowledgeGraphService Function(DatabaseBackend)? _knowledgeGraphFactory;
  final TaskRepository Function(DatabaseBackend)? _taskRepositoryFactory;
  final WorkflowRunRepository Function(DatabaseBackend)? _workflowRunRepositoryFactory;
  final AgentExecutionRepository Function(DatabaseBackend)? _agentExecutionRepositoryFactory;
  final WorkflowStepExecutionRepository Function(DatabaseBackend)? _workflowStepExecutionRepositoryFactory;
  final ExecutionRepositoryTransactor Function(DatabaseBackend)? _executionRepositoryTransactorFactory;
  final ReviewFeedbackRepository Function(DatabaseBackend)? _reviewFeedbackRepositoryFactory;
  final EmbeddingProvider Function()? _embeddingProviderFactory;
  final ExitFn _exitFn;
  final bool personalMemoryEnabled;
  final bool serving;
  bool get _standaloneMode => !serving && !personalMemoryEnabled;

  PostgresInterlock? get writer => switch (hostedTaskBackend) {
    PostgresBackend(:final writer) when serving => writer,
    _ => null,
  };
  final CanonicalIndexReconciler? _injectedIndexReconciler;
  final CredentialRegistry _credentialRegistry;
  final GuardAuditLogger? _auditLogger;
  final String? Function(RunOrigin origin)? _workRefusal;

  static final _log = Logger('StorageWiring');

  late SessionService _sessions;
  late MessageService _messages;
  DatabaseBackend? _taskBackend;
  FileExecutionStore? _fileExecutionStore;
  EmbeddingProvider? _embeddingProvider;
  late TaskRepository _taskRepository;
  late AgentExecutionRepository _agentExecutionRepository;
  late WorkflowStepExecutionRepository _workflowStepExecutionRepository;
  late ExecutionRepositoryTransactor _executionRepositoryTransactor;
  late TaskService _taskService;
  late TurnTraceService _traceService;
  ReviewFeedbackRepository? _reviewFeedbackRepository;
  PromptJobRunRepository? _promptJobRuns;
  late TaskEventService _taskEventService;
  late TaskEventRecorder _taskEventRecorder;

  /// Shares one reservation owner across route rebuilds.
  late final WebhookDeliveryStore webhookDeliveries = openWebhookDeliveryStore(
    p.join(config.server.dataDir, 'webhook_deliveries'),
  );

  late TurnStateStore _turnStateStore;
  bool _turnStateOpened = false;
  MemoryCorpusService? _memoryCorpus;
  IndexHealthStore? _indexHealth;
  MemoryFileService? _memoryFile;
  FullTextIndex? _memoryIndex;
  FullTextIndex? _conversationIndex;
  ConversationIndexProjection? _conversationProjection;
  ConversationIndexer? _conversationIndexer;
  ConversationSearchService? _conversationSearch;
  HybridSearch? _memoryHybridSearch;
  HybridSearch? _conversationHybridSearch;
  VectorSynchronizer? _memoryVectorSynchronizer;
  VectorSynchronizer? _conversationVectorSynchronizer;
  bool _readableWorkspacesReady = true;
  bool _conversationProjectionReady = false;
  VectorSynchronizer? _evidenceVectorSynchronizer;
  var _memoryIndexRebuilt = false;
  TemporalKnowledgeGraphService? _kg;
  EvidenceStore? _evidence;
  EvidenceSearch? _evidenceSearch;
  late KvService _kvService;
  late WorkflowRunRepository _workflowRunRepository;
  SearchBackend? _searchService;
  final Map<String, WorkspaceMemoryContext> _memoryContexts = {};
  final Map<String, WorkspaceMemoryContext> _retainedMemoryContexts = {};
  final Map<String, SearchBackend> _workspaceSearchBackends = {};

  SessionService get sessions => _sessions;
  MessageService get messages => _messages;
  TaskRepository get taskRepository => _taskRepository;
  AgentExecutionRepository get agentExecutionRepository => _agentExecutionRepository;
  WorkflowStepExecutionRepository get workflowStepExecutionRepository => _workflowStepExecutionRepository;
  ExecutionRepositoryTransactor get executionRepositoryTransactor => _executionRepositoryTransactor;
  TaskService get taskService => _taskService;
  TurnTraceService get traceService => _traceService;

  /// The review feedback record; `null` in standalone runs, which keep none.
  ReviewFeedbackRepository? get reviewFeedbackRepository => _reviewFeedbackRepository;

  /// The prompt-job run record; `null` in standalone runs, which compose no scheduler.
  PromptJobRunRepository? get promptJobRuns => _promptJobRuns;

  /// The prepared PostgreSQL task backend of a hosted composition; `null` in standalone runs.
  DatabaseBackend? get hostedTaskBackend => _standaloneMode ? null : _taskBackend;
  TaskEventService get taskEventService => _taskEventService;
  TaskEventRecorder get taskEventRecorder => _taskEventRecorder;
  TurnStateStore get turnStateStore => _turnStateStore;
  MemoryCorpusService get memoryCorpus => _memoryCorpus ?? _missingPersonalMemory('memoryCorpus');
  MemoryCorpusService? get personalMemoryCorpus => _memoryCorpus;
  IndexHealthStore get indexHealth => _indexHealth ?? _missingPersonalMemory('indexHealth');
  MemoryFileService get memoryFile => _memoryFile ?? _missingPersonalMemory('memoryFile');
  MemoryFileService? get personalMemoryFile => _memoryFile;
  FullTextIndex get memoryIndex => _memoryIndex ?? _missingPersonalMemory('memoryIndex');
  FullTextIndex get conversationIndex => _conversationIndex ?? _missingPersonalMemory('conversationIndex');
  ConversationSearchService get conversationSearch =>
      _conversationSearch ?? _missingPersonalMemory('conversationSearch');
  TemporalKnowledgeGraphService get kg => _kg ?? _missingPersonalMemory('kg');
  EvidenceStore get evidence => _evidence ?? _missingPersonalMemory('evidence');
  EvidenceSearch get evidenceSearch => _evidenceSearch ?? _missingPersonalMemory('evidence search');
  KvService get kvService => _kvService;
  WorkflowRunRepository get workflowRunRepository => _workflowRunRepository;
  SearchBackend get searchBackend => _searchService ?? _missingPersonalMemory('searchBackend');
  Iterable<WorkspaceMemoryContext> get memoryContexts => _memoryContexts.values;
  Iterable<WorkspaceMemoryContext> get adminMemoryContexts => [
    ..._memoryContexts.values,
    ..._retainedMemoryContexts.values,
  ];

  WorkspaceMemoryContext get ownerMemoryContext =>
      _memoryContexts['owner'] ?? _missingPersonalMemory('ownerMemoryContext');

  WorkspaceMemoryContext? memoryContextForWorkspace(AgentWorkspace? workspace) {
    if (workspace == null) return _memoryContexts['owner'];
    final context = _memoryContexts[workspace.storagePrincipal];
    if (context == null || context.directory != workspace.directory) return null;
    return context;
  }

  SearchBackend searchBackendFor(String principal) =>
      _workspaceSearchBackends[principal] ?? (throw StateError('Memory workspace is unavailable: $principal'));

  Future<WorkspaceMemoryContext> memoryContextForCaller({
    required String? sessionId,
    required String? agentId,
    MemoryCallerKind callerKind = MemoryCallerKind.ordinary,
    MemoryAccess access = MemoryAccess.read,
  }) async {
    if (callerKind == MemoryCallerKind.deployment) return ownerMemoryContext;
    if (sessionId == null || sessionId.isEmpty) {
      throw MemoryAccessRefused('Memory access requires a pinned session workspace');
    }
    final session = await _sessions.getSession(sessionId);
    if (session == null) throw MemoryAccessRefused('Memory access session is unavailable: $sessionId');
    final workspace = session.workspace;
    if (workspace == null) {
      if (callerKind == MemoryCallerKind.ordinary && agentId != null && agentId != 'main') {
        throw MemoryAccessRefused('Agent "$agentId" has no pinned memory workspace');
      }
      return ownerMemoryContext;
    }
    if (callerKind == MemoryCallerKind.ordinary && agentId != workspace.agentId) {
      throw MemoryAccessRefused('Memory caller does not match the pinned session workspace');
    }
    final context =
        memoryContextForWorkspace(workspace) ??
        (throw MemoryAccessRefused('Pinned memory workspace is unavailable: ${workspace.storagePrincipal}'));
    final allowed = switch (access) {
      MemoryAccess.read => context.allowsRead,
      MemoryAccess.write => context.allowsWrite,
    };
    if (!allowed) {
      throw MemoryAccessRefused(
        'Agent "${workspace.agentId}" has no ${access.name} grant for its pinned memory workspace',
      );
    }
    return context;
  }

  Never _missingPersonalMemory(String service) =>
      throw StateError('StorageWiring.$service is not composed without personal memory');

  Future<void> wire() async {
    final sessionsDir = _standaloneMode ? p.join(config.standaloneDir, 'sessions') : config.sessionsDir;
    // Only unit tests inject a backend that is not PostgreSQL. It keeps sessions, KV and turn state in files.
    PostgresBackend? postgres;
    try {
      if (_standaloneMode) {
        await _wireFileExecutionStorage();
      } else {
        final injected = _taskBackendFactory;
        final backend = _taskBackend = injected != null
            ? await injected(config.dartclawDbPath)
            : await const InstallationOpener().call(
                config,
                auditLogger: _auditLogger,
                onFatalLoss: (error) {
                  _log.severe(error.message);
                  _exitFn(1);
                },
              );
        if (backend is PostgresBackend) postgres = backend;
        if (personalMemoryEnabled) {
          await _wirePersonalMemoryBeforeTaskStorage();
          if (_hybridEnabled) _ensureEmbeddingProvider();
          if (postgres != null) await validatePostgresFtsLanguage(postgres, config.database.ftsLanguage);
          await _wirePostgresIndex(backend);
        }
        _agentExecutionRepository =
            _agentExecutionRepositoryFactory?.call(backend) ?? DatabaseAgentExecutionRepository(backend);
        _workflowStepExecutionRepository =
            _workflowStepExecutionRepositoryFactory?.call(backend) ?? DatabaseWorkflowStepExecutionRepository(backend);
        _executionRepositoryTransactor =
            _executionRepositoryTransactorFactory?.call(backend) ?? DatabaseExecutionRepositoryTransactor(backend);
        _taskRepository = _taskRepositoryFactory?.call(backend) ?? DatabaseTaskRepository(backend);
        if (personalMemoryEnabled) {
          _kg =
              _knowledgeGraphFactory?.call(backend) ??
              TemporalKnowledgeGraphService(backend, factSearch: PostgresFactSearch(config.database.ftsLanguage));
        }
        _traceService = TurnTraceService(backend);
        _taskEventService = TaskEventService(backend);
        _taskEventRecorder = TaskEventRecorder(eventService: _taskEventService, eventBus: _eventBus);
        _reviewFeedbackRepository =
            _reviewFeedbackRepositoryFactory?.call(backend) ?? ReviewFeedbackRepository(backend);
        _workflowRunRepository = _workflowRunRepositoryFactory?.call(backend) ?? DatabaseWorkflowRunRepository(backend);
        _taskService = TaskService(
          _taskRepository,
          effects: postgres == null ? null : TaskEffects(postgres),
          agentExecutionRepository: _agentExecutionRepository,
          executionTransactor: _executionRepositoryTransactor,
          eventBus: _eventBus,
          eventRecorder: _taskEventRecorder,
          reviewFeedback: _reviewFeedbackRepository,
          workflowRuns: _workflowRunRepository,
          workRefusal: _workRefusal,
        );

        _promptJobRuns = PromptJobRunRepository(backend, installed: postgres != null);
        if (postgres != null) {
          _turnStateStore = TurnStateStore.postgres(postgres);
          _turnStateOpened = true;
        } else {
          await _openTurnStateStore();
        }
      }
    } catch (e, st) {
      try {
        await closeBackends();
      } on Object {
        _log.warning('Storage cleanup failed after task database startup failure');
      }
      try {
        if (_turnStateOpened) await _turnStateStore.dispose();
      } on Object {
        _log.warning('Turn state cleanup failed after task database startup failure');
      }
      _log.severe(
        !_standaloneMode
            ? 'Cannot open task database at ${config.dartclawDbPath}'
            : 'Cannot open standalone execution store at ${config.standaloneExecutionPath}',
        e,
        st,
      );
      _exitFn(1);
    }

    final conversations = postgres == null
        ? null
        : PostgresConversations(
            postgres,
            language: config.database.ftsLanguage,
            attachments: PostgresAttachments(postgres),
          );
    if (conversations == null) await Directory(sessionsDir).create(recursive: true);
    _sessions = SessionService(baseDir: sessionsDir, eventBus: _eventBus, conversations: conversations);
    _messages = MessageService(
      baseDir: sessionsDir,
      retentionForSession: _sessions.retentionFor,
      conversations: conversations,
    );

    _kvService = conversations == null
        ? KvService(filePath: _standaloneMode ? p.join(config.standaloneDir, 'kv.json') : config.kvPath)
        : KvService.postgres(postgres!);

    if (personalMemoryEnabled) {
      if (conversations != null) {
        for (final context in memoryContexts) {
          await conversations.bindReviews(context.principal, context.corpus);
        }
      }
      await _wirePersonalMemoryAfterTaskStorage();
      await _sessions.getOrCreateMainSession();
    }
  }

  Future<void> wireHeadlessExecutionFiles() async {
    if (!_standaloneMode) throw StateError('Headless execution files requested for server storage');
    await _sessions.getOrCreateMainSession();
    await _openTurnStateStore();
  }

  Future<void> _openTurnStateStore() async {
    final turnStatePath = p.join(_standaloneMode ? config.standaloneDir : config.server.dataDir, 'turn_state.json');
    try {
      Directory(p.dirname(turnStatePath)).createSync(recursive: true);
      _turnStateStore = openTurnStateStore(turnStatePath);
      _turnStateOpened = true;
    } catch (e, st) {
      await closeBackends();
      _log.severe('Cannot open turn state store at $turnStatePath', e, st);
      _exitFn(1);
    }
  }

  Future<void> _wireFileExecutionStorage() async {
    final store = _fileExecutionStore = await FileExecutionStore.open(config.standaloneExecutionPath);
    _agentExecutionRepository = FileAgentExecutionRepository(store);
    _workflowStepExecutionRepository = FileWorkflowStepExecutionRepository(store);
    _executionRepositoryTransactor = store;
    _taskRepository = FileTaskRepository(store);
    _traceService = TurnTraceService.file(store);
    _taskEventService = TaskEventService.file(store);
    _taskEventRecorder = TaskEventRecorder(eventService: _taskEventService, eventBus: _eventBus);
    _workflowRunRepository = FileWorkflowRunRepository(store);
    _taskService = TaskService(
      _taskRepository,
      agentExecutionRepository: _agentExecutionRepository,
      executionTransactor: _executionRepositoryTransactor,
      eventBus: _eventBus,
      eventRecorder: _taskEventRecorder,
      workflowRuns: _workflowRunRepository,
      workRefusal: _workRefusal,
    );
  }

  Future<void> _wirePersonalMemoryBeforeTaskStorage() async {
    final policy = ManagedMemoryPolicy(config);
    final managedDefinitions = config.agent.definitions.where(
      (definition) =>
          definition.workspace != null &&
          definition.workspaceConfigurationError == null &&
          policy.allowsCorpus(definition),
    );
    WorkspaceService(dataDir: config.server.dataDir)
        .validateManagedAgents(managedDefinitions.map((definition) => definition.workspace!));

    final memoryCorpus = _memoryCorpus = MemoryCorpusService(workspaceDir: config.workspaceDir);
    try {
      final result = await MemoryPreflight(workspaceDir: config.workspaceDir, corpusService: memoryCorpus).preflight();
      _log.info(result.render());
      final currentManifest = await memoryCorpus.manifest();
      _memoryContexts['owner'] = WorkspaceMemoryContext(
        workspace: null,
        principal: 'owner',
        directory: config.workspaceDir,
        corpus: memoryCorpus,
        manifest: currentManifest,
        health: IndexHealthStore(workspaceDir: config.workspaceDir),
        file: MemoryFileService(corpusService: memoryCorpus),
        allowsRead: true,
        allowsWrite: true,
      );
    } on MemoryPreflightException catch (e, st) {
      await memoryCorpus.close();
      _log.severe(
        e.stage == MemoryPreflight.legacyDialectStage
            ? 'Memory corpus preflight failed before derived indexing: this workspace was refused'
            : 'Memory corpus preflight failed before derived indexing',
        e,
        st,
      );
      _exitFn(1);
    } on Object catch (e, st) {
      await memoryCorpus.close();
      _log.severe('Memory corpus preflight failed before derived indexing', e, st);
      _exitFn(1);
    }

    for (final definition in managedDefinitions) {
      final workspace = definition.workspace;
      if (workspace == null) continue;
      final corpus = MemoryCorpusService(workspaceDir: workspace.directory);
      try {
        final result = await MemoryPreflight(workspaceDir: workspace.directory, corpusService: corpus).preflight();
        _log.info('${workspace.storagePrincipal}: ${result.render()}');
        final manifest = await corpus.manifest();
        _memoryContexts[workspace.storagePrincipal] = WorkspaceMemoryContext(
          workspace: workspace,
          principal: workspace.storagePrincipal,
          directory: workspace.directory,
          corpus: corpus,
          manifest: manifest,
          health: IndexHealthStore(workspaceDir: workspace.directory),
          file: MemoryFileService(corpusService: corpus),
          allowsRead: policy.allowsRead(definition),
          allowsWrite: policy.allowsWrite(definition),
        );
      } on Object catch (error, stackTrace) {
        if (policy.allowsRead(definition)) _readableWorkspacesReady = false;
        await corpus.close();
        _log.severe(
          '${workspace.storagePrincipal} memory corpus preflight failed; this workspace is unavailable',
          error,
          stackTrace,
        );
      }
    }

    final managedRoot = Directory(AgentWorkspace.managedRootFor(config.server.dataDir));
    if (managedRoot.existsSync() &&
        FileSystemEntity.typeSync(managedRoot.path, followLinks: false) == FileSystemEntityType.directory) {
      for (final child in managedRoot.listSync(followLinks: false)) {
        if (child is! Directory) continue;
        final id = p.basename(child.path);
        if (_memoryContexts.containsKey('agent:$id')) continue;
        try {
          final workspace = AgentWorkspace.managed(
            agentId: id,
            dataDir: config.server.dataDir,
            ownerWorkspaceDir: config.workspaceDir,
          );
          WorkspaceService(dataDir: config.server.dataDir).validateManagedAgents([workspace]);
          if (FileSystemEntity.typeSync(workspace.directory, followLinks: false) != FileSystemEntityType.directory ||
              !MemoryCorpusService.hasCanonicalState(workspaceDir: workspace.directory) ||
              MemoryCorpusService.readPersistedStatus(workspaceDir: workspace.directory) == null) {
            continue;
          }
          final corpus = MemoryCorpusService(workspaceDir: workspace.directory);
          final manifest = await corpus.manifest();
          _retainedMemoryContexts[workspace.storagePrincipal] = WorkspaceMemoryContext(
            workspace: workspace,
            principal: workspace.storagePrincipal,
            directory: workspace.directory,
            corpus: corpus,
            manifest: manifest,
            health: IndexHealthStore(workspaceDir: workspace.directory),
            file: MemoryFileService(corpusService: corpus),
            allowsRead: false,
            allowsWrite: false,
          );
        } on Object catch (error) {
          _log.warning('Retained memory corpus $id is unavailable: $error');
        }
      }
    }

    _indexHealth = ownerMemoryContext.health;
  }

  void _ensureEmbeddingProvider() {
    if (_embeddingProvider != null) return;
    try {
      _embeddingProvider =
          _embeddingProviderFactory?.call() ??
          createConfiguredEmbeddingProvider(config, credentials: _credentialRegistry);
    } on Object catch (error, stackTrace) {
      _log.warning('Embedding provider setup failed; hybrid retrieval is unavailable', error, stackTrace);
    }
  }

  Future<void> _wirePostgresIndex(DatabaseBackend backend) async {
    for (final context in adminMemoryContexts.where(
      (context) => context.allowsRead || _retainedMemoryContexts.containsKey(context.principal),
    )) {
      final target = TransactionalRebuildTarget(
        backend,
        indexFactory: (tx) => _openSearchIndex(tx, PostgresFtsTable.memoryChunks, withinTransaction: true),
      );
      final injected = _injectedIndexReconciler;
      final reconciler = context.principal == 'owner' && injected != null
          ? injected
          : CanonicalIndexReconciler(healthStore: context.health, target: target);
      try {
        // The file manifest authenticates text, independent of PostgreSQL's
        // language-specific lexemes. A settings change can leave that manifest current.
        final wrongLanguage =
            backend is PostgresBackend &&
            (await backend.query(
              'SELECT 1 FROM memory_chunks WHERE user_id=? AND content_tsv IS DISTINCT FROM to_tsvector(?::regconfig,text) LIMIT 1',
              [context.principal, config.database.ftsLanguage],
            )).isNotEmpty;
        final repair = wrongLanguage ? reconciler.reconcileBatched : reconciler.ensureCurrentBatched;
        final recovery = await repair(
          rowBatches: () => _canonicalRowBatches(context),
          canonicalRevision: context.manifest.collectionRevision,
          canonicalFingerprint: context.manifest.fingerprint,
          authenticateComplete: () => context.corpus.authenticate(context.manifest),
          userId: context.principal,
        );
        _memoryIndexRebuilt = _memoryIndexRebuilt || recovery.rebuilt;
        _log.info(
          '${context.principal} memory index ${recovery.health.state.name} at collection revision '
          '${recovery.revision} (${recovery.rowCount} rows)',
        );
      } on Object catch (error, stackTrace) {
        _log.severe(
          '${context.principal} memory index recovery failed; canonical memory remains available',
          error,
          stackTrace,
        );
      }
    }
    _memoryIndex = _openSearchIndex(backend, PostgresFtsTable.memoryChunks, withinTransaction: false);
  }

  Future<void> _wirePersonalMemoryAfterTaskStorage() async {
    _conversationProjection = ConversationIndexProjection(
      sessions: _sessions,
      messages: _messages,
      configuredPrincipals: _memoryContexts.keys.toSet(),
    );

    _memoryFile = ownerMemoryContext.file;
    final memoryIndex = _memoryIndex ??= _openSearchIndex(
      _taskBackend!,
      PostgresFtsTable.memoryChunks,
      withinTransaction: false,
    );
    final conversationIndex = _conversationIndex = _openSearchIndex(
      _taskBackend!,
      PostgresFtsTable.conversationChunks,
      withinTransaction: false,
    );

    PostgresVectorIndex? installedConversationVectors;
    const projectionKey = 'search:conversation-projection';
    const projectionVersion = 'lifetime-originals';
    final needsProjection = await _kvService.get(projectionKey) != projectionVersion;
    try {
      if (_messages.conversations != null || _memoryIndexRebuilt || _hybridEnabled || needsProjection) {
        await _conversationProjection!.rebuild(conversationIndex);
        _conversationProjectionReady = await _conversationProjection!.authenticateComplete();
        if (_conversationProjectionReady && needsProjection) await _kvService.set(projectionKey, projectionVersion);
      } else {
        await _conversationProjection!.reconcileRetired(conversationIndex);
      }
      if (_taskBackend case final PostgresBackend backend) {
        final vectors = PostgresVectorIndex(backend, table: VectorTable.conversationChunks);
        if (await vectors.isInstalled()) {
          installedConversationVectors = vectors;
          await vectors.deleteUnlinked();
        }
      }
    } on Object catch (error, stackTrace) {
      _log.severe('Conversation index reconciliation failed', error, stackTrace);
    }
    await _activateHybrid(memoryIndex: memoryIndex, conversationIndex: conversationIndex);
    _evidenceSearch = await _wireEvidence(_taskBackend!);
    final indexer = _conversationIndexer = ConversationIndexer(
      index: conversationIndex,
      sessions: _sessions,
      messages: _messages,
      synchronizeVectors: (documentIds, {required userId, required retiring}) async {
        try {
          if (retiring && installedConversationVectors != null) {
            await installedConversationVectors.deleteUnlinked(userId: userId);
          } else if (_conversationVectorSynchronizer != null && documentIds.isNotEmpty) {
            final result = await _conversationVectorSynchronizer!.synchronize(documentIds, userId: userId);
            _logVectorDegradations(result);
          }
        } on Object catch (error, stackTrace) {
          _log.warning(
            'Conversation vector reconciliation failed; the lexical mutation remains current',
            error,
            stackTrace,
          );
        }
      },
    );
    if (_messages.conversations == null || _conversationVectorSynchronizer != null) _messages.registerObserver(indexer);
    _sessions.registerObserver(indexer);
    _conversationSearch = ConversationSearchService(
      index: conversationIndex,
      query: _conversationHybridSearch?.search,
      userIds: await _conversationPrincipals(),
      projection: _conversationProjection,
    );

    final searchBackend = _searchService = createSearchBackend(
      index: memoryIndex,
      workspaceDir: config.workspaceDir,
      indexHealthProbe: _probeIndexHealth,
      evidence: evidenceSearch,
      personalBackend: _memoryHybridSearch == null
          ? null
          : HybridSearchBackend(search: _memoryHybridSearch!, toMemoryResult: MemoryIndexProjection.toSearchResult),
    );
    _workspaceSearchBackends['owner'] = searchBackend;
    for (final context in adminMemoryContexts.where((context) => context.principal != 'owner')) {
      _workspaceSearchBackends[context.principal] = createSearchBackend(
        index: memoryIndex,
        indexHealthProbe: () => _probeWorkspaceIndexHealth(context),
        personalBackend: _memoryHybridSearch == null
            ? null
            : HybridSearchBackend(search: _memoryHybridSearch!, toMemoryResult: MemoryIndexProjection.toSearchResult),
      );
    }
    for (final context in adminMemoryContexts) {
      _registerMemoryProjection(context, memoryIndex);
    }
  }

  Future<void> _vectorWork = Future.value();

  /// Waits for queued search projections without closing the writer.
  Future<void> get idle async {
    await _conversationIndexer?.idle;
    await _vectorWork;
  }

  // Bind the entire provider wait to the initiating writer's admission.
  // Restart derives interrupted work from committed chunks.
  Future<void> _afterLexicalCommit(Future<VectorSynchronizationResult> Function() work) async {
    Future<void> project() async {
      try {
        _logVectorDegradations(await work());
      } on Object catch (error, stack) {
        _log.warning('Vector update failed; lexical search is current', error, stack);
      }
    }

    final backend = _taskBackend;
    if (backend is! PostgresBackend) return project();
    _vectorWork = backend.writer!.admit(() => _vectorWork.then((_) => project()));
  }

  Future<EvidenceSearch> _wireEvidence(DatabaseBackend backend) async {
    final lexical = _openSearchIndex(backend, PostgresFtsTable.evidenceChunks, withinTransaction: false);
    final provider = _embeddingProvider;
    if (backend is PostgresBackend) {
      await EvidenceStore(backend, ftsLanguage: config.database.ftsLanguage).rebuildIndex();
    }
    if (provider == null) {
      _evidence = EvidenceStore(backend, ftsLanguage: config.database.ftsLanguage);
      return EvidenceProjection.bindLexicalSearch(lexical);
    }

    final vectors = PostgresVectorIndex(backend, table: VectorTable.evidenceChunks);
    final synchronizer = _evidenceVectorSynchronizer = _evidenceSynchronizer(lexical, vectors, provider);
    await _afterLexicalCommit(() => synchronizer.rebuild(userId: EvidenceProjection.userId));
    _evidence = EvidenceStore(
      backend,
      ftsLanguage: config.database.ftsLanguage,
      afterCommit: (ids) => _afterLexicalCommit(() => synchronizer.synchronize(ids, userId: EvidenceProjection.userId)),
    );
    final hybrid = HybridSearch(
      lexicalIndex: lexical,
      vectorIndex: vectors,
      embeddingProvider: provider,
      sourceLayer: 'evidence',
    );
    return (String query, {required int limit, DomainLabels? anyLabelOf, SearchDiagnosticsSink? diagnostics}) =>
        hybrid.search(
          query,
          userId: EvidenceProjection.userId,
          limit: limit,
          anyLabelOf: anyLabelOf,
          diagnostics: diagnostics,
        );
  }

  FullTextIndex _openSearchIndex(DatabaseBackend backend, PostgresFtsTable table, {required bool withinTransaction}) {
    final injected = _searchIndexFactory;
    if (injected != null) {
      return injected(backend, table, withinTransaction: withinTransaction);
    }
    return withinTransaction
        ? PostgresFtsIndex.withinTransaction(backend, table: table, language: config.database.ftsLanguage)
        : PostgresFtsIndex(backend, table: table, language: config.database.ftsLanguage);
  }

  void _registerMemoryProjection(WorkspaceMemoryContext context, FullTextIndex memoryIndex) {
    final searchBackend = searchBackendFor(context.principal);
    context.corpus.registerPostCommitProjection((projection, result) async {
      List<SearchDocument>? publishedDocuments;
      try {
        if (!projection.isComplete) {
          final priorHealth = await context.health.read(
            canonicalRevision: projection.baseRevision,
            canonicalFingerprint: projection.baseFingerprint,
          );
          if (!priorHealth.isCurrent(projection.baseRevision, projection.baseFingerprint)) {
            throw StateError('incremental projection requires a healthy base index');
          }
        }
        final documents = MemoryIndexProjection.documents(projection.corpus, principal: context.principal);
        if (projection.isComplete) {
          await memoryIndex.replaceAll(documents, userId: context.principal);
        } else {
          await memoryIndex.upsert(documents, userId: context.principal, retire: projection.priorRecordIds);
        }
        await searchBackend.indexAfterWrite();
        await memoryIndex.verifyIntegrity();
        await _verifyProjection(
          memoryIndex,
          documents,
          projection.isComplete ? const <String>{} : projection.priorRecordIds,
          complete: projection.isComplete,
          userId: context.principal,
        );
        await context.health.recordHealthy(
          canonicalRevision: result.collectionRevision,
          canonicalFingerprint: result.fingerprint,
        );
        publishedDocuments = documents;
      } on Object catch (error) {
        try {
          await context.health.recordDegraded(
            canonicalRevision: result.collectionRevision,
            canonicalFingerprint: result.fingerprint,
            stage: 'incrementalProjection',
            reason: error,
          );
        } on Object catch (healthError, stackTrace) {
          _log.warning(
            'Memory index projection and degraded-health persistence failed: $error; $healthError',
            stackTrace,
          );
        }
      }
      final synchronizer = _memoryVectorSynchronizer;
      final committed = publishedDocuments;
      if (synchronizer == null || committed == null) return;
      await _afterLexicalCommit(
        () => projection.isComplete
            ? synchronizer.rebuild(userId: context.principal)
            : synchronizer.synchronize({
                ...committed.map((doc) => doc.id),
                ...projection.priorRecordIds,
              }, userId: context.principal),
      );
    });
  }

  Future<void> _activateHybrid({required FullTextIndex memoryIndex, required FullTextIndex conversationIndex}) async {
    final provider = _embeddingProvider;
    if (!_hybridEnabled || provider == null) {
      if (_hybridEnabled) await _discardHybridRuntime();
      return;
    }

    try {
      final backend = _taskBackend!;
      final memoryVectorIndex = PostgresVectorIndex(backend, table: VectorTable.memoryChunks);
      final conversationVectorIndex = PostgresVectorIndex(backend, table: VectorTable.conversationChunks);
      _memoryHybridSearch = HybridSearch(
        lexicalIndex: memoryIndex,
        vectorIndex: memoryVectorIndex,
        embeddingProvider: provider,
        sourceLayer: 'memory',
      );
      _conversationHybridSearch = HybridSearch(
        lexicalIndex: conversationIndex,
        vectorIndex: conversationVectorIndex,
        embeddingProvider: provider,
        sourceLayer: 'conversation',
      );
      _memoryVectorSynchronizer = VectorSynchronizer(
        lexicalIndex: memoryIndex,
        vectorIndex: memoryVectorIndex,
        embeddingProvider: provider,
        sourceLayer: 'memory',
      );
      _conversationVectorSynchronizer = VectorSynchronizer(
        lexicalIndex: conversationIndex,
        vectorIndex: conversationVectorIndex,
        embeddingProvider: provider,
        sourceLayer: 'conversation',
      );
    } on Object catch (error, stackTrace) {
      _log.warning('Vector store setup failed; hybrid retrieval is unavailable', error, stackTrace);
      await _discardHybridRuntime();
      return;
    }

    for (final context in _memoryContexts.values.where((context) => context.allowsRead)) {
      final health = await _probeWorkspaceIndexHealth(context);
      if (health.isCurrent(health.canonicalRevision, health.canonicalFingerprint)) {
        await _afterLexicalCommit(() => _memoryVectorSynchronizer!.rebuild(userId: context.principal));
      }
    }
    if (!_conversationProjectionReady) return;
    for (final principal in await _conversationPrincipals()) {
      await _afterLexicalCommit(() => _conversationVectorSynchronizer!.rebuild(userId: principal));
    }
  }

  Future<Set<String>> _conversationPrincipals() async => {
    ..._memoryContexts.keys,
    for (final session in await _sessions.listSessions(
      types: SessionType.values.where((type) => type.isChatFacing).toList(),
    ))
      SessionService.persistedPrincipal(session),
  };

  /// Searches personal memory only when hybrid retrieval and current-index evidence are available.
  Future<List<SearchResult>?> inspectMemorySearch(
    String query, {
    int limit = 20,
    SearchDiagnosticsSink? diagnostics,
  }) async {
    final hybrid = _memoryHybridSearch;
    if (hybrid == null) return null;
    final buffered = <SearchDiagnostics>[];
    final guarded = await ComposedSearchBackend.queryCurrentIndex<List<SearchResult>>(
      query: () => hybrid.search(query, userId: 'owner', limit: limit, diagnostics: buffered.add),
      indexHealthProbe: _probeIndexHealth,
    );
    final results = guarded.result;
    if (results == null) return null;
    if (diagnostics != null) {
      for (final value in buffered) {
        diagnostics(value);
      }
    }
    return results;
  }

  /// Reports whether every readable workspace and the conversations are searchable, with vector coverage in hybrid mode.
  ///
  /// Returns null when a projection failed at startup or a check cannot run. Only the administrator receives this
  /// cross-principal signal. Keep owner counts scoped.
  Future<bool?> retrievalCurrent() async {
    if (!_readableWorkspacesReady || !_conversationProjectionReady) return null;
    try {
      final vectors = _hybridEnabled ? await _vectorsCurrent() : true;
      if (vectors != true) return vectors;
      for (final context in _memoryContexts.values.where((context) => context.allowsRead)) {
        final health = await _probeWorkspaceIndexHealth(context);
        if (!health.isCurrent(health.canonicalRevision, health.canonicalFingerprint)) return false;
      }
      return true;
    } on Object {
      return null;
    }
  }

  Future<bool?> _vectorsCurrent() async {
    final memory = _memoryVectorSynchronizer;
    final conversations = _conversationVectorSynchronizer;
    final evidence = _evidenceVectorSynchronizer;
    if (memory == null || conversations == null || evidence == null) return null;
    if (await evidence.missingCount(userId: EvidenceProjection.userId) > 0) return false;
    for (final context in _memoryContexts.values.where((context) => context.allowsRead)) {
      if (await memory.missingCount(userId: context.principal) > 0) return false;
    }
    for (final principal in await _conversationPrincipals()) {
      if (await conversations.missingCount(userId: principal) > 0) return false;
    }
    return true;
  }

  /// Counts current memory chunks without usable vectors, or returns null when hybrid is unavailable.
  Future<int?> memoryMissingVectorCount() => _missingVectorCount(_memoryVectorSynchronizer);

  /// Counts current conversation chunks without usable vectors, or returns null when hybrid is unavailable.
  Future<int?> conversationMissingVectorCount() => _missingVectorCount(_conversationVectorSynchronizer);

  Future<int?> _missingVectorCount(VectorSynchronizer? synchronizer) async {
    if (synchronizer == null) return null;
    try {
      return await synchronizer.missingCount(userId: 'owner');
    } on Object catch (error, stackTrace) {
      _log.warning('Vector completeness count failed', error, stackTrace);
      return null;
    }
  }

  void _logVectorDegradations(VectorSynchronizationResult result) {
    for (final degradation in result.degradations) {
      if (degradation.reason == 'embeddingFailure') {
        final recovery = config.search.embedding.provider == EmbeddingProviderKind.local
            ? 'Run dartclaw search download-model, then dartclaw rebuild-index.'
            : 'Check the configured embedding endpoint, then run dartclaw rebuild-index.';
        _log.warning('${degradation.layer} vector reconciliation could not embed current text. $recovery');
      } else {
        _log.warning('${degradation.layer} vector reconciliation degraded: ${degradation.reason}');
      }
    }
  }

  Future<void> dispose() async {
    await _taskService.dispose();
    await disposeTurnStateStore();
    for (final context in adminMemoryContexts) {
      await context.corpus.close();
    }
    await closeBackends();
  }

  Future<void> disposeTurnStateStore() async {
    if (_turnStateOpened) await _turnStateStore.dispose();
  }

  Future<void> closeBackends() async {
    await idle;
    Object? failure;
    StackTrace? failureStack;
    Future<void> close(Future<void> Function() action) async {
      try {
        await action();
      } on Object catch (error, stackTrace) {
        failure ??= error;
        failureStack ??= stackTrace;
      }
    }

    await close(() async => _embeddingProvider?.dispose());
    _embeddingProvider = null;
    await close(() async => _taskBackend?.close());
    await close(() async => _fileExecutionStore?.close());
    if (failure case final error?) Error.throwWithStackTrace(error, failureStack!);
  }

  Future<void> _discardHybridRuntime() async {
    _memoryHybridSearch = null;
    _conversationHybridSearch = null;
    _memoryVectorSynchronizer = null;
    _conversationVectorSynchronizer = null;
    _evidenceVectorSynchronizer = null;
    final provider = _embeddingProvider;
    _embeddingProvider = null;
    try {
      await provider?.dispose();
    } on Object catch (error, stackTrace) {
      _log.warning('Embedding provider cleanup failed', error, stackTrace);
    }
  }

  Stream<List<SearchDocument>> _canonicalRowBatches(WorkspaceMemoryContext context) async* {
    final manifest = context.manifest;
    for (final path in manifest.paths) {
      if (path == 'MEMORY.md' || path == 'MEMORY.audit.md' || path.startsWith('memory/legacy/')) continue;
      final selection = await context.corpus.selectPaths([path]);
      if (selection.collectionRevision != manifest.collectionRevision ||
          selection.fingerprint != manifest.fingerprint) {
        throw StateError('Canonical memory changed during index reconciliation');
      }
      yield MemoryIndexProjection.documents(selection.corpus, principal: context.principal);
    }
  }

  Future<void> _verifyProjection(
    FullTextIndex index,
    List<SearchDocument> expected,
    Set<String> priorRecordIds, {
    required bool complete,
    String userId = 'owner',
  }) async {
    final byId = {for (final document in expected) document.id: document};
    final stored = await index.fetch({...priorRecordIds, ...byId.keys}, userId: userId);
    if (stored.length != byId.length) throw StateError('Index document count mismatch');
    for (final document in stored) {
      final expectedDocument = byId[document.id];
      if (expectedDocument == null ||
          !_equalStrings(document.chunks, expectedDocument.chunks) ||
          !_equalMetadata(document.metadata, expectedDocument.metadata) ||
          document.timestamp != expectedDocument.timestamp) {
        throw StateError('Index document identity mismatch');
      }
    }
    final expectedCount = MemoryIndexProjection.chunkCount(expected);
    final actualCount = await index.count(userId: userId);
    if (complete ? actualCount != expectedCount : actualCount < expectedCount) {
      throw StateError('Index row count mismatch');
    }
  }

  static bool _equalStrings(List<String> left, List<String> right) {
    if (left.length != right.length) return false;
    for (var index = 0; index < left.length; index++) {
      if (left[index] != right[index]) return false;
    }
    return true;
  }

  static bool _equalMetadata(Map<String, String> left, Map<String, String> right) {
    if (left.length != right.length) return false;
    for (final entry in left.entries) {
      if (right[entry.key] != entry.value) return false;
    }
    return true;
  }

  Future<IndexHealthEvidence> _probeIndexHealth() async {
    return _probeWorkspaceIndexHealth(ownerMemoryContext);
  }

  Future<IndexHealthEvidence> _probeWorkspaceIndexHealth(WorkspaceMemoryContext context) async {
    final manifest = await context.corpus.manifest();
    if (_indexHealth == null) {
      return IndexHealthEvidence(
        state: IndexHealthState.unknown,
        canonicalRevision: manifest.collectionRevision,
        canonicalFingerprint: manifest.fingerprint,
        reason: 'Index health evidence is unavailable.',
        action: 'Run dartclaw rebuild-index.',
      );
    }
    try {
      return await context.health.read(
        canonicalRevision: manifest.collectionRevision,
        canonicalFingerprint: manifest.fingerprint,
      );
    } on Object {
      return IndexHealthEvidence(
        state: IndexHealthState.unknown,
        canonicalRevision: manifest.collectionRevision,
        canonicalFingerprint: manifest.fingerprint,
        reason: 'Index health evidence is unavailable.',
        action: 'Run dartclaw rebuild-index.',
      );
    }
  }

  bool get _hybridEnabled => config.search.backend == 'hybrid';
}

VectorSynchronizer _evidenceSynchronizer(FullTextIndex lexical, VectorIndex vectors, EmbeddingProvider provider) =>
    VectorSynchronizer(
      lexicalIndex: lexical,
      vectorIndex: vectors,
      embeddingProvider: provider,
      sourceLayer: 'evidence',
    );

/// Reconciles the shared corpus offline without exposing unfiltered hits to the command.
Future<VectorSynchronizationResult> rebuildEvidenceVectors(
  DatabaseBackend backend, {
  required String language,
  required EmbeddingProvider provider,
  VectorIndex Function(DatabaseBackend, VectorTable)? vectorIndexFactory,
}) {
  final lexical = PostgresFtsIndex(backend, table: PostgresFtsTable.evidenceChunks, language: language);
  final vectors =
      vectorIndexFactory?.call(backend, VectorTable.evidenceChunks) ??
      PostgresVectorIndex(backend, table: VectorTable.evidenceChunks);
  return _evidenceSynchronizer(lexical, vectors, provider).rebuild(userId: EvidenceProjection.userId);
}

/// Shared opening boundary for server entry points and offline commands.
interface class InstallationOpener {
  const new({this.writerFactory});

  final PostgresInterlock Function(Future<void> Function(PostgresBackend) reconcile)? writerFactory;

  static PostgresInterlock _servingWriter(Future<void> Function(PostgresBackend) recover) =>
      PostgresInterlock(reconcile: recover);

  /// The caller retains the validated writer until all mutations finish.
  Future<PostgresBackend> call(
    DartclawConfig config, {
    GuardAuditLogger? auditLogger,
    bool initialize = false,
    void Function(StorageException)? onFatalLoss,
  }) => _open(
    config,
    installation: _installation(config),
    initialize: initialize,
    onFatalLoss: onFatalLoss,
    auditLogger: auditLogger,
  );

  /// Manual init may save configuration for an empty pair. Only doctor --fix publishes the marker.
  Future<void> checkManualSetup(DartclawConfig config) async {
    final backend = await _open(config);
    try {
      await PostgresSchemaGate.checkEmptyNamespace(backend, databaseIdentity: backend.databaseIdentity);
    } finally {
      await backend.close();
    }
  }

  /// Keeps inspection and validation in one read-only transaction beside a live owner.
  Future<T> inspect<T>(DartclawConfig config, Future<T> Function(DatabaseBackend) read) async {
    final backend = await _open(config);
    try {
      return await backend.transaction((tx) async {
        await tx.execute('SET TRANSACTION READ ONLY');
        await PostgresSchemaGate.validateCurrent(
          tx,
          databaseIdentity: backend.databaseIdentity,
          installation: _installation(config),
        );
        return read(tx);
      });
    } finally {
      await backend.close();
    }
  }

  PostgresInstallation _installation(DartclawConfig config) =>
      PostgresInstallation(Directory(config.server.dataDir), hybrid: config.search.backend == 'hybrid');

  Future<PostgresBackend> _open(
    DartclawConfig config, {
    PostgresInstallation? installation,
    GuardAuditLogger? auditLogger,
    bool initialize = false,
    void Function(StorageException)? onFatalLoss,
  }) {
    final connection = resolveDatabaseDsn(
      config.database,
      credentials: CredentialRegistry(credentials: config.credentials),
    );
    return PostgresBackend.open(
      dsn: connection.dsn,
      auditLogger: auditLogger,
      credentialRef: connection.credentialRef,
      poolSize: config.database.poolSize,
      writer: installation == null
          ? null
          : (writerFactory ?? _servingWriter)((backend) async {
              await PostgresConversations.reconcileSettlements(backend);
              await PostgresAttachments(backend).reconcile();
              await ChannelClaims(backend).reconcile();
              await ScheduleFires(backend).reconcile();
              await WorkflowEffects(backend).reconcile();
              await TaskEffects(backend).reconcile();
              await KnowledgeImports(
                backend,
                MemoryCorpusService(workspaceDir: config.workspaceDir),
                WikiPageStore(workspaceDir: config.workspaceDir),
              ).reconcile();
            }),
      installation: installation,
      initialize: initialize,
      onFatalLoss: onFatalLoss ?? (error) => Logger('StorageWiring').severe(error.message),
    );
  }
}

/// Resolves one configured database reference without opening a connection.
({String dsn, String credentialRef}) resolveDatabaseDsn(DatabaseConfig database, {CredentialRegistry? credentials}) {
  final url = database.url;
  final credential = database.credential;
  if (url != null && credential != null) {
    throw StorageConnectionException(
      operation: 'resolve database credential',
      guidance: 'Configure exactly one of database.url or database.credential.',
    );
  }
  if (url != null) {
    final reference = database.urlEnvVars.isEmpty ? 'database.url' : database.urlEnvVars.join(', ');
    if (url.trim().isEmpty) {
      throw StorageConnectionException(
        operation: 'resolve database credential',
        databaseIdentity: reference,
        guidance: 'Set the referenced environment variable before starting DartClaw.',
      );
    }
    return (dsn: url, credentialRef: reference);
  }
  if (credential != null) {
    final entry = credentials?.namedEntry(credential);
    if (entry == null) {
      throw StorageConnectionException(
        operation: 'resolve database credential',
        databaseIdentity: credential,
        guidance: 'Configure the named credential as a generic api_key entry.',
      );
    }
    if (!entry.isApiKeyCredential) {
      throw StorageConnectionException(
        operation: 'resolve database credential',
        databaseIdentity: credential,
        guidance: 'Use a generic api_key credential for the PostgreSQL connection URL.',
      );
    }
    if (entry.secret.trim().isEmpty) {
      final variables = entry.envVars.isEmpty ? '' : ' Set ${entry.envVars.join(' or ')}.';
      throw StorageConnectionException(
        operation: 'resolve database credential',
        databaseIdentity: credential,
        guidance: 'The named credential resolves to an empty value.$variables',
      );
    }
    return (dsn: entry.secret, credentialRef: credential);
  }
  throw StorageConnectionException(
    operation: 'resolve database credential',
    guidance: 'Configure exactly one of database.url or database.credential.',
  );
}
