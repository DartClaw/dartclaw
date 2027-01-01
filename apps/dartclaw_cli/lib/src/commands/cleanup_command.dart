import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show
        InstallationOpener,
        configuredCronJobs,
        SessionMaintenanceService,
        TaskService,
        TaskEffects,
        MaintenanceReport,
        MaintenanceAction,
        formatByteSize;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        WorkflowEffects,
        RuntimeArtifactsPruneReport,
        DatabaseWorkflowRunRepository,
        WorkflowRun,
        WorkflowRuntimeArtifactsPruner;

import 'config_loader.dart';

typedef CleanupWriteLine = void Function(String line);
typedef CleanupExitFn = void Function(int code);

/// Runs the session maintenance pipeline: prune, cap, retention.
class CleanupCommand extends Command<void> {
  final DartclawConfig? _config;
  final CleanupWriteLine _writeLine;
  final CleanupExitFn _exitFn;
  final InstallationOpener _openInstallation;

  new({
    DartclawConfig? config,
    CleanupWriteLine? writeLine,
    CleanupExitFn? exitFn,
    InstallationOpener openInstallation = const InstallationOpener(),
  }) : _config = config,
       _writeLine = writeLine ?? stdout.writeln,
       _exitFn = exitFn ?? exit,
       _openInstallation = openInstallation {
    argParser.addFlag('dry-run', negatable: false, help: 'Preview changes without applying');
    argParser.addFlag('enforce', negatable: false, help: 'Apply changes regardless of config mode');
  }

  @override
  String get name => 'cleanup';

  @override
  String get description => 'Run maintenance (session prune/cap/retention, workflow artifact retention)';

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

    final modeOverride = dryRun
        ? MaintenanceMode.warn
        : enforce
        ? MaintenanceMode.enforce
        : null;
    final applies =
        (modeOverride ?? config.sessions.maintenanceConfig.mode) == MaintenanceMode.enforce ||
        config.workflow.runtimeArtifactsRetention.pruneAfterDays > 0 &&
            (modeOverride ?? config.workflow.runtimeArtifactsRetention.mode) == MaintenanceMode.enforce;
    final bool warned;
    if (!applies) {
      warned = await _openInstallation.inspect(config, (tx) => _maintain(config, modeOverride, tx));
    } else {
      final owner = await _openInstallation(config);
      try {
        warned = await owner.writer!.admit(() => _maintain(config, modeOverride, owner));
      } finally {
        await owner.close();
      }
    }
    _exitFn(warned ? 1 : 0);
  }

  Future<bool> _maintain(DartclawConfig config, MaintenanceMode? modeOverride, DatabaseBackend backend) async {
    final sessions = SessionService(
      baseDir: config.sessionsDir,
      conversations: PostgresConversations(backend, language: config.database.ftsLanguage),
    );

    final hasConfiguredChannels = config.channels.channelConfigs.values.any((c) => c['enabled'] == true);
    final activeChannelKeys = <String>{};
    if (hasConfiguredChannels) {
      final channelSessions = await sessions.listSessions(type: SessionType.channel);
      for (final s in channelSessions) {
        if (s.channelKey != null) activeChannelKeys.add(s.channelKey!);
      }
    }

    final maintenance = SessionMaintenanceService(
      sessions: sessions,
      config: config.sessions.maintenanceConfig,
      activeChannelKeys: activeChannelKeys,
      activeJobIds: configuredCronJobs(config),
      fires: ScheduleFires(backend),
      backend: backend,
      taskService: TaskService(
        DatabaseTaskRepository(backend),
        effects: TaskEffects(backend),
        workflowRuns: DatabaseWorkflowRunRepository(backend),
      ),
      artifactRetentionDays: config.tasks.artifactRetentionDays,
      dataDir: config.server.dataDir,
    );

    final report = await maintenance.run(modeOverride: modeOverride);
    _printReport(report, modeOverride: modeOverride);

    final retentionWarnings = await _runWorkflowArtifactRetention(config, backend, modeOverride: modeOverride);
    return report.warnings.isNotEmpty || retentionWarnings;
  }

  /// Prunes runtime-artifacts of old completed runs when retention is enabled.
  ///
  /// Returns true when the pass surfaced warnings (drives the exit code).
  Future<bool> _runWorkflowArtifactRetention(
    DartclawConfig config,
    DatabaseBackend backend, {
    MaintenanceMode? modeOverride,
  }) async {
    final retention = config.workflow.runtimeArtifactsRetention;
    if (retention.pruneAfterDays <= 0) return false;

    final completedRuns = <WorkflowRun>[];
    try {
      for (final run in await DatabaseWorkflowRunRepository(backend).list()) {
        if (!run.status.terminal || run.status == WorkflowRunStatus.failed) continue;
        try {
          await WorkflowEffects(backend).requireSettled(run.id, recovering: true);
        } on StateError {
          continue;
        }
        completedRuns.add(run);
      }
    } catch (e) {
      _writeLine('WARNING: workflow artifact retention skipped (database read failed): $e');
      return true;
    }

    final pruner = WorkflowRuntimeArtifactsPruner(config: retention, dataDir: config.server.dataDir);
    PostgresInterlock.current?.checkAdmission();
    final report = pruner.run(completedRuns, modeOverride: modeOverride);

    _printRetentionReport(report, modeOverride: modeOverride);
    return report.warnings.isNotEmpty;
  }

  void _printReport(MaintenanceReport report, {MaintenanceMode? modeOverride}) {
    _writeLine('Session Maintenance Report');
    _writeLine('──────────────────────────');
    _writeLine('Mode:             ${_modeSource(report.mode, modeOverride)}');
    _writeLine('Sessions:         ${report.totalSessions} total');
    _writeLine('');

    final preview = report.mode == MaintenanceMode.warn;
    final actions = report.actions.where((a) => preview || a.applied).toList();
    for (final action in actions) {
      _writeLine('${preview ? "Planned" : "Applied"}: ${action.sessionId} ${action.reason}');
    }
    if (actions.isEmpty) {
      _writeLine('No actions needed.');
    } else {
      _writeLine('Actions:');

      final archived = actions.where((a) => a.actionType == 'archive').toList();
      if (archived.isNotEmpty) {
        final reasons = _groupByReason(archived);
        _writeLine('  Archived:       ${archived.length} session${archived.length == 1 ? '' : 's'} ($reasons)');
      }

      final deleted = actions.where((a) => a.reason == 'cron_retention').toList();
      if (deleted.isNotEmpty) {
        final reasons = _groupByReason(deleted);
        _writeLine('  Deleted:        ${deleted.length} session${deleted.length == 1 ? '' : 's'} ($reasons)');
      }
    }

    for (final line in report.inventory) {
      _writeLine(line);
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
      _writeLine(
        isEnforce ? 'Disk unlinked:   ${formatByteSize(reclaimed)}' : 'Planned bytes:   ${formatByteSize(reclaimed)}',
      );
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
