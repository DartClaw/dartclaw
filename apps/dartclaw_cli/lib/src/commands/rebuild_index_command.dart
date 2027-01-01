import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show
        InstallationOpener,
        ManagedMemoryPolicy,
        WorkspaceService,
        createConfiguredEmbeddingProvider,
        rebuildEvidenceVectors;
import 'package:dartclaw_search/dartclaw_search.dart';

import 'config_loader.dart';

typedef RebuildIndexFactory = FullTextIndex Function(DatabaseBackend backend, PostgresFtsTable table);
typedef RebuildTargetFactory = IndexRebuildTarget Function(DatabaseBackend backend, PostgresFtsTable table);
typedef RebuildVectorIndexFactory = VectorIndex Function(DatabaseBackend backend, VectorTable table);

class RebuildIndexCommand extends Command<void> {
  final DartclawConfig? _config;
  final void Function(String)? _writeLine;
  final CanonicalIndexReconciler? _indexReconciler;
  final void Function(int) _exitFn;
  final DatabaseBackendFactory? _taskBackendFactory;
  final InstallationOpener _openInstallation;
  final EmbeddingProvider Function()? _embeddingProviderFactory;
  final RebuildIndexFactory? _indexFactory;
  final RebuildTargetFactory? _rebuildTargetFactory;
  final RebuildVectorIndexFactory? _vectorIndexFactory;

  new({
    DartclawConfig? config,
    void Function(String)? writeLine,
    CanonicalIndexReconciler? indexReconciler,
    void Function(int)? exitFn,
    DatabaseBackendFactory? taskBackendFactory,
    InstallationOpener openInstallation = const InstallationOpener(),
    EmbeddingProvider Function()? embeddingProviderFactory,
    RebuildIndexFactory? indexFactory,
    RebuildTargetFactory? rebuildTargetFactory,
    RebuildVectorIndexFactory? vectorIndexFactory,
  }) : _config = config,
       _writeLine = writeLine,
       _indexReconciler = indexReconciler,
       _exitFn = exitFn ?? exit,
       _openInstallation = openInstallation,
       _taskBackendFactory = taskBackendFactory,
       _embeddingProviderFactory = embeddingProviderFactory,
       _indexFactory = indexFactory,
       _rebuildTargetFactory = rebuildTargetFactory,
       _vectorIndexFactory = vectorIndexFactory {
    argParser.addFlag('json', negatable: false, help: 'Output the rebuild result as JSON');
  }

  @override
  String get name => 'rebuild-index';

  @override
  String get description =>
      'Rebuild the memory, conversation and evidence search indexes offline (stop DartClaw first)';

  @override
  Future<void> run() async {
    final config = _config ?? loadCliConfig(configPath: globalResults?['config'] as String?);
    final write = _writeLine ?? stdout.writeln;
    final json = argResults?['json'] as bool? ?? false;
    final workspaceFailures = <Map<String, String>>[];

    void writeFailure(String message) => write(
      json
          ? jsonEncode({'error': message, if (workspaceFailures.isNotEmpty) 'workspaceFailures': workspaceFailures})
          : message,
    );

    if (!json) {
      for (final w in config.warnings) {
        write('WARNING: $w');
      }
    }
    if (!json) write('WARNING: DartClaw must remain stopped until rebuild-index completes.');

    final memoryPolicy = ManagedMemoryPolicy(config);
    final rebuildDefinitions = config.agent.definitions
        .where(
          (definition) =>
              definition.workspace != null &&
              definition.workspaceConfigurationError == null &&
              memoryPolicy.allowsRead(definition),
        )
        .toList(growable: false);
    try {
      WorkspaceService(dataDir: config.server.dataDir)
          .validateManagedAgents(rebuildDefinitions.map((definition) => definition.workspace!));
    } on StateError catch (error) {
      writeFailure(error.message);
      _exitFn(1);
      return;
    }

    final corpusService = MemoryCorpusService(workspaceDir: config.workspaceDir);
    DatabaseBackend? backend;
    EmbeddingProvider? embeddingProvider;
    final workspaceCorpora =
        <
          ({
            AgentWorkspace workspace,
            MemoryCorpusService corpus,
            MemoryCorpusManifest manifest,
            IndexHealthStore health,
          })
        >[];
    final hybrid = config.search.backend == 'hybrid';
    MessageService? messages;
    var failed = false;
    try {
      final database = backend = await (_taskBackendFactory?.call(config.dartclawDbPath) ?? _openInstallation(config));
      if (database is PostgresBackend) {
        await validatePostgresFtsLanguage(database, config.database.ftsLanguage);
      }
      final preflight = await MemoryPreflight(
        workspaceDir: config.workspaceDir,
        corpusService: corpusService,
      ).preflight();
      if (!json) write(preflight.render());
      final manifest = await corpusService.manifest();
      for (final definition in rebuildDefinitions) {
        final workspace = definition.workspace;
        if (workspace == null) continue;
        final corpus = MemoryCorpusService(workspaceDir: workspace.directory);
        try {
          final scopedPreflight = await MemoryPreflight(
            workspaceDir: workspace.directory,
            corpusService: corpus,
          ).preflight();
          if (!json) write('${workspace.storagePrincipal}: ${scopedPreflight.render()}');
          workspaceCorpora.add((
            workspace: workspace,
            corpus: corpus,
            manifest: await corpus.manifest(),
            health: IndexHealthStore(workspaceDir: workspace.directory),
          ));
        } on Object catch (error) {
          await corpus.close();
          if (json) {
            workspaceFailures.add({
              'principal': workspace.storagePrincipal,
              'stage': 'memory-corpus-preflight',
              'message': '$error',
            });
          } else {
            write('${workspace.storagePrincipal}: memory corpus preflight failed: $error');
          }
          failed = true;
        }
      }
      final health = IndexHealthStore(workspaceDir: config.workspaceDir);
      final language = config.database.ftsLanguage;
      final target =
          _rebuildTargetFactory?.call(database, PostgresFtsTable.memoryChunks) ??
          TransactionalRebuildTarget(
            database,
            indexFactory: (tx) =>
                PostgresFtsIndex.withinTransaction(tx, table: PostgresFtsTable.memoryChunks, language: language),
          );
      final reconciler = _indexReconciler ?? CanonicalIndexReconciler(healthStore: health, target: target);
      Stream<List<SearchDocument>> documents(
        MemoryCorpusService corpus,
        MemoryCorpusManifest sourceManifest, {
        String principal = 'owner',
      }) async* {
        for (final path in sourceManifest.paths) {
          if (path == 'MEMORY.md' || path == 'MEMORY.audit.md' || path.startsWith('memory/legacy/')) continue;
          final selection = await corpus.selectPaths([path]);
          if (selection.collectionRevision != sourceManifest.collectionRevision ||
              selection.fingerprint != sourceManifest.fingerprint) {
            throw StateError('Canonical memory changed during index reconciliation');
          }
          yield MemoryIndexProjection.documents(selection.corpus, principal: principal);
        }
      }

      final result = await reconciler.reconcileBatched(
        rowBatches: () => documents(corpusService, manifest),
        canonicalRevision: manifest.collectionRevision,
        canonicalFingerprint: manifest.fingerprint,
        authenticateComplete: () => corpusService.authenticate(manifest),
      );
      final conversationIndex =
          _indexFactory?.call(database, PostgresFtsTable.conversationChunks) ??
          PostgresFtsIndex(database, table: PostgresFtsTable.conversationChunks, language: config.database.ftsLanguage);
      final memoryIndex =
          _indexFactory?.call(database, PostgresFtsTable.memoryChunks) ??
          PostgresFtsIndex(database, table: PostgresFtsTable.memoryChunks, language: config.database.ftsLanguage);
      for (final scoped in workspaceCorpora) {
        final target =
            _rebuildTargetFactory?.call(database, PostgresFtsTable.memoryChunks) ??
            TransactionalRebuildTarget(
              database,
              indexFactory: (tx) => PostgresFtsIndex.withinTransaction(
                tx,
                table: PostgresFtsTable.memoryChunks,
                language: config.database.ftsLanguage,
              ),
            );
        try {
          final scopedResult = await CanonicalIndexReconciler(healthStore: scoped.health, target: target)
              .reconcileBatched(
                rowBatches: () =>
                    documents(scoped.corpus, scoped.manifest, principal: scoped.workspace.storagePrincipal),
                canonicalRevision: scoped.manifest.collectionRevision,
                canonicalFingerprint: scoped.manifest.fingerprint,
                authenticateComplete: () => scoped.corpus.authenticate(scoped.manifest),
                userId: scoped.workspace.storagePrincipal,
              );
          if (!json) {
            write(
              '${scoped.workspace.storagePrincipal}: rebuilt ${scopedResult.rowCount} entries at collection revision '
              '${scopedResult.revision}',
            );
          }
        } on Object catch (error) {
          if (json) {
            workspaceFailures.add({
              'principal': scoped.workspace.storagePrincipal,
              'stage': 'memory-index-rebuild',
              'message': '$error',
            });
          } else {
            write('${scoped.workspace.storagePrincipal}: memory index rebuild failed: $error');
          }
          failed = true;
        }
      }
      final originals = database is PostgresBackend ? PostgresConversations(database, language: language) : null;
      final sessions = SessionService(baseDir: config.sessionsDir, conversations: originals);
      messages = MessageService(baseDir: config.sessionsDir, conversations: originals);
      final conversationProjection = ConversationIndexProjection(
        sessions: sessions,
        messages: messages,
        configuredPrincipals: {'owner', for (final scoped in workspaceCorpora) scoped.workspace.storagePrincipal},
      );
      final conversation = await conversationProjection.rebuild(conversationIndex);
      if (originals != null) await EvidenceStore(database, ftsLanguage: language).rebuildIndex();
      final vectorCounts = <String, int?>{};
      final vectorDegradations = <String>[];
      if (hybrid) {
        await corpusService.authenticate(manifest);
        if (!await conversationProjection.authenticateComplete()) {
          throw StateError('Conversation source changed during index reconciliation');
        }
        final provider = embeddingProvider =
            _embeddingProviderFactory?.call() ?? createConfiguredEmbeddingProvider(config);
        final memoryPrincipals = {'owner', for (final scoped in workspaceCorpora) scoped.workspace.storagePrincipal};
        final writer = database is PostgresBackend ? database.writer : null;
        Future<void> repair(String name, String principal, Future<VectorSynchronizationResult> Function() work) async {
          final key = '${name}UnembeddedCount';
          final label = principal == 'owner' ? name : '$name:$principal';
          try {
            final vectors = await (writer?.admit(work) ?? work());
            if (principal == 'owner') vectorCounts[key] = vectors.unembeddedCount;
            if (vectors.degradations.isNotEmpty) vectorDegradations.add(label);
          } on Exception {
            if (principal == 'owner') vectorCounts[key] = null;
            vectorDegradations.add(label);
          }
        }

        Future<void> repairCorpus(
          String name,
          FullTextIndex index,
          VectorTable table,
          Iterable<String> principals,
        ) async {
          final synchronizer = VectorSynchronizer(
            lexicalIndex: index,
            vectorIndex: _vectorIndexFactory?.call(database, table) ?? PostgresVectorIndex(database, table: table),
            embeddingProvider: provider,
            sourceLayer: name,
          );
          for (final principal in principals) {
            await repair(name, principal, () => synchronizer.rebuild(userId: principal));
          }
        }

        await repairCorpus('memory', memoryIndex, VectorTable.memoryChunks, memoryPrincipals);
        if (originals != null) {
          await repair(
            'evidence',
            EvidenceProjection.userId,
            () => rebuildEvidenceVectors(
              database,
              language: language,
              provider: provider,
              vectorIndexFactory: _vectorIndexFactory,
            ),
          );
        }
        await repairCorpus('conversation', conversationIndex, VectorTable.conversationChunks, conversation.principals);
      }
      if (json) {
        write(
          jsonEncode({
            'canonicalRevision': result.revision,
            'indexedRows': result.rowCount,
            'health': result.health.state.name,
            // The human path reads this off the preflight report; the JSON path had no way to see it.
            'reconciled': preflight.status == MemoryPreflightStatus.reconciled,
            'conversationMessages': conversation.messageCount,
            'conversationSessions': conversation.sessionCount,
            ...vectorCounts,
            if (vectorDegradations.isNotEmpty) 'vectorDegradedCorpora': vectorDegradations,
            if (workspaceFailures.isNotEmpty) 'workspaceFailures': workspaceFailures,
          }),
        );
      } else {
        write(
          'Rebuilt index: ${result.rowCount} entries at collection revision ${result.revision}; '
          'health=${result.health.state.name}',
        );
        write(
          'Rebuilt conversation index: ${conversation.messageCount} messages from '
          '${conversation.sessionCount} sessions',
        );
        if (hybrid) {
          write(
            'Unembedded chunks: memory=${vectorCounts['memoryUnembeddedCount'] ?? 'unavailable'}, '
            'conversation=${vectorCounts['conversationUnembeddedCount'] ?? 'unavailable'}',
          );
          if (vectorDegradations.isNotEmpty) {
            write(
              'Lexical indexes are current; vector recovery is incomplete. '
              '${config.search.embedding.provider == EmbeddingProviderKind.local ? 'Run dartclaw search download-model, then retry rebuild-index.' : 'Check the configured embedding endpoint and retry rebuild-index.'}',
            );
          }
        }
      }
    } on StorageException catch (error) {
      writeFailure(error.message);
      failed = true;
    } catch (_) {
      writeFailure('Memory index rebuild failed. Check index health and retry rebuild-index.');
      failed = true;
    } finally {
      try {
        await messages?.dispose();
      } finally {
        try {
          await embeddingProvider?.dispose();
        } finally {
          try {
            await backend?.close();
          } finally {
            try {
              for (final scoped in workspaceCorpora) {
                await scoped.corpus.close();
              }
            } finally {
              await corpusService.close();
            }
          }
        }
      }
    }
    if (failed) _exitFn(1);
  }
}
