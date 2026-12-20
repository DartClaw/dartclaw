import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show SessionMaintenanceService, MaintenanceReport, MaintenanceAction, formatByteSize, resolveDatabaseDsn;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show RuntimeArtifactsPruneReport, DatabaseWorkflowRunRepository, WorkflowRun, WorkflowRuntimeArtifactsPruner;

import 'config_loader.dart';

typedef CleanupWriteLine = void Function(String line);
typedef CleanupExitFn = void Function(int code);

/// Runs the session maintenance pipeline: prune, cap, retention, disk budget.
class CleanupCommand extends Command<void> {
  final DartclawConfig? _config;
  final CleanupWriteLine _writeLine;
  final CleanupExitFn _exitFn;
  final DatabaseBackendFactory? _taskBackendFactory;

  new({
    DartclawConfig? config,
    CleanupWriteLine? writeLine,
    CleanupExitFn? exitFn,
    DatabaseBackendFactory? taskBackendFactory,
  }) : _config = config,
       _writeLine = writeLine ?? stdout.writeln,
       _exitFn = exitFn ?? exit,
       _taskBackendFactory = taskBackendFactory {
    argParser.addFlag('dry-run', negatable: false, help: 'Preview changes without applying');
    argParser.addFlag('enforce', negatable: false, help: 'Apply changes regardless of config mode');
  }

  @override
  String get name => 'cleanup';

  @override
  String get description => 'Run maintenance (session prune/cap/retention/disk budget, workflow artifact retention)';

  @override
  Future<void> run() async {
    final dryRun = argResults!['dry-run'] as bool;
    final enforce = argResults!['enforce'] as bool;

    if (dryRun && enforce) {
      throw UsageException('Cannot use --dry-run and --enforce together', usage);
    }

    final config = _config ?? loadCliConfig(configPath: globalResults?['config'] as String?);

    for (final w in config.warnings) {
      _writeLine('WARNING: $w');
    }

    final sessions = SessionService(baseDir: config.sessionsDir);

    // Derive protected channel keys from config
    final hasConfiguredChannels = config.channels.channelConfigs.values.any((c) => c['enabled'] == true);
    final activeChannelKeys = <String>{};
    if (hasConfiguredChannels) {
      final channelSessions = await sessions.listSessions(type: SessionType.channel);
      for (final s in channelSessions) {
        if (s.channelKey != null) activeChannelKeys.add(s.channelKey!);
      }
    }

    // Keep sessions for declared jobs even when the schedule cannot load.
    final activeJobIds = config.scheduling.jobs
        .map((job) => SchedulingConfig.configuredJobId(job) as String?)
        .whereType<String>()
        .toSet();

    // Determine mode override
    MaintenanceMode? modeOverride;
    if (dryRun) {
      modeOverride = MaintenanceMode.warn;
    } else if (enforce) {
      modeOverride = MaintenanceMode.enforce;
    }

    final maintenance = SessionMaintenanceService(
      sessions: sessions,
      config: config.sessions.maintenanceConfig,
      activeChannelKeys: activeChannelKeys,
      activeJobIds: activeJobIds,
      sessionsDir: config.sessionsDir,
    );

    final applies = (modeOverride ?? config.sessions.maintenanceConfig.mode) == MaintenanceMode.enforce;
    final retained = applies ? await sessions.listSessions(types: SessionType.values) : const <Session>[];
    final report = await maintenance.run(modeOverride: modeOverride);
    _printReport(report, modeOverride: modeOverride);

    final retentionWarnings = await _runWorkflowArtifactRetention(config, modeOverride: modeOverride);

    final removed = {
      for (final action in report.actions)
        if (action.applied && (action.reason == 'disk_budget' || action.reason == 'cron_retention')) action.sessionId,
    };
    final projectionWarning = await _retireConversationRows(
      config,
      retained.where((session) => removed.contains(session.id)),
    );
    _exitFn(report.warnings.isNotEmpty || retentionWarnings || projectionWarning ? 1 : 0);
  }

  Future<bool> _retireConversationRows(DartclawConfig config, Iterable<Session> deleted) async {
    final byPrincipal = <String, Set<String>>{};
    for (final session in deleted) {
      byPrincipal.putIfAbsent(SessionService.persistedPrincipal(session), () => {}).add(session.id);
    }
    if (byPrincipal.isEmpty) return false;

    try {
      final backend = await _openBackend(config);
      try {
        await PostgresSchemaGate.validateCurrent(backend, databaseIdentity: 'configured PostgreSQL database');
        final lexical = PostgresFtsIndex(
          backend,
          table: PostgresFtsTable.conversationChunks,
          language: config.database.ftsLanguage,
        );
        final vectors = PostgresVectorIndex(backend, table: VectorTable.conversationChunks);
        final vectorAvailable = await vectors.isInstalled();
        for (final MapEntry(key: principal, value: ids) in byPrincipal.entries) {
          await ConversationIndexProjection.retireSessions(lexical, userId: principal, sessionIds: ids);
          if (vectorAvailable) await vectors.deleteUnlinked(userId: principal);
        }
      } finally {
        await backend.close();
      }
      return false;
    } catch (error) {
      _writeLine(
        'WARNING: conversation projection cleanup failed. Run dartclaw rebuild-index while the server is stopped. $error',
      );
      return true;
    }
  }

  Future<DatabaseBackend> _openBackend(DartclawConfig config) {
    final factory =
        _taskBackendFactory ??
        postgresBackendFactory(
          config.database,
          resolveDsn: (database) =>
              resolveDatabaseDsn(database, credentials: CredentialRegistry(credentials: config.credentials)),
          auditLogger: GuardAuditLogger(dataDir: config.server.dataDir),
        );
    return factory(config.dartclawDbPath);
  }

  /// Prunes runtime-artifacts of old completed runs when retention is enabled.
  ///
  /// Returns true when the pass surfaced warnings (drives the exit code). Opens
  /// the authoritative store only when retention is enabled, so a fresh data
  /// directory with no runs stays a no-op.
  Future<bool> _runWorkflowArtifactRetention(DartclawConfig config, {MaintenanceMode? modeOverride}) async {
    final retention = config.workflow.runtimeArtifactsRetention;
    if (retention.pruneAfterDays <= 0) return false;

    final List<WorkflowRun> completedRuns;
    try {
      final backend = await _openBackend(config);
      try {
        await PostgresSchemaGate.validateCurrent(backend, databaseIdentity: 'configured PostgreSQL database');
        final repository = DatabaseWorkflowRunRepository(backend);
        completedRuns = (await repository.list()).where((run) => run.status.terminal).toList();
      } finally {
        // Best-effort close: a close error must not mask the original outcome.
        try {
          await backend.close();
        } catch (_) {}
      }
    } catch (e) {
      _writeLine('WARNING: workflow artifact retention skipped (database read failed): $e');
      return true;
    }

    final pruner = WorkflowRuntimeArtifactsPruner(config: retention, dataDir: config.server.dataDir);
    final report = pruner.run(completedRuns, modeOverride: modeOverride);

    _printRetentionReport(report, modeOverride: modeOverride);
    return report.warnings.isNotEmpty;
  }

  void _printReport(MaintenanceReport report, {MaintenanceMode? modeOverride}) {
    _writeLine('Session Maintenance Report');
    _writeLine('──────────────────────────');
    _writeLine('Mode:             ${_modeSource(report.mode, modeOverride)}');
    _writeLine('Sessions:         ${report.totalSessions} total');
    _writeLine('Disk usage:       ${formatByteSize(report.totalDiskBytes)}');
    _writeLine('');

    if (report.actions.isEmpty) {
      _writeLine('No actions needed.');
    } else {
      _writeLine('Actions:');

      final archived = report.actions.where((a) => a.actionType == 'archive').toList();
      if (archived.isNotEmpty) {
        final reasons = _groupByReason(archived);
        _writeLine('  Archived:       ${archived.length} session${archived.length == 1 ? '' : 's'} ($reasons)');
      }

      final deleted = report.actions.where((a) => a.actionType == 'delete').toList();
      if (deleted.isNotEmpty) {
        final reasons = _groupByReason(deleted);
        _writeLine('  Deleted:        ${deleted.length} session${deleted.length == 1 ? '' : 's'} ($reasons)');
      }

      if (report.diskReclaimedBytes > 0) {
        _writeLine('  Disk reclaimed: ${formatByteSize(report.diskReclaimedBytes)}');
      }
    }

    _printWarnings(report.warnings);
  }

  void _printRetentionReport(RuntimeArtifactsPruneReport report, {MaintenanceMode? modeOverride}) {
    final isEnforce = report.mode == MaintenanceMode.enforce;
    final verb = isEnforce ? 'Pruned' : 'Would prune';
    // In enforce mode a failed delete is still recorded as an action (applied:
    // false) and surfaces under Warnings — report only the deletions that
    // actually applied so the count never overstates what was removed.
    final reported = isEnforce ? report.actions.where((a) => a.applied).toList() : report.actions;
    final reclaimed = isEnforce ? reported.fold<int>(0, (sum, a) => sum + a.reclaimedBytes) : report.reclaimedBytes;

    _writeLine('');
    _writeLine('Workflow Runtime-Artifacts Retention');
    _writeLine('────────────────────────────────────');
    _writeLine('Mode:             ${_modeSource(report.mode, modeOverride)}');

    if (reported.isEmpty) {
      _writeLine('No runtime-artifacts to prune.');
    } else {
      _writeLine('$verb:           ${reported.length} run${reported.length == 1 ? '' : 's'}');
      _writeLine('Disk reclaimed:   ${formatByteSize(reclaimed)}');
      for (final action in reported) {
        _writeLine('  - ${action.runId} (${formatByteSize(action.reclaimedBytes)})');
      }
    }

    _printWarnings(report.warnings);
  }

  String _modeSource(MaintenanceMode mode, MaintenanceMode? modeOverride) {
    if (modeOverride == null) return '${mode.toYaml()} (config)';
    final flag = modeOverride == MaintenanceMode.warn ? 'dry-run' : 'enforce';
    return '${mode.toYaml()} (--$flag override)';
  }

  void _printWarnings(List<String> warnings) {
    if (warnings.isNotEmpty) {
      _writeLine('');
      _writeLine('Warnings:');
      for (final warning in warnings) {
        _writeLine('  - $warning');
      }
    }
  }

  String _groupByReason(List<MaintenanceAction> actions) {
    final counts = <String, int>{};
    for (final a in actions) {
      counts[a.reason] = (counts[a.reason] ?? 0) + 1;
    }
    return counts.entries.map((e) => '${e.key}: ${e.value}').join(', ');
  }
}
