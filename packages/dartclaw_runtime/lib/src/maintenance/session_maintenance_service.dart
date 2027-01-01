import 'dart:io';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import '../audit/audit_log_reader.dart';
import '../scheduling/schedule_service.dart';
import '../templates/helpers.dart' show formatByteSize;
import '../task/task_service.dart';
import '../conversation/inbox_service.dart';

final _log = Logger('SessionMaintenanceService');

/// A single action taken or planned during maintenance.
class MaintenanceAction {
  final String sessionId;

  /// 'archive' or 'delete'.
  final String actionType;

  /// 'stale', 'count_cap', 'cron_retention', or 'artifact_retention'.
  final String reason;

  /// True if the action was applied (enforce mode), false if only planned (warn mode).
  final bool applied;

  const new({required this.sessionId, required this.actionType, required this.reason, required this.applied});
}

/// Summary of a maintenance run.
class MaintenanceReport {
  final MaintenanceMode mode;
  final int sessionsArchived;
  final int sessionsDeleted;
  final int artifactsDeleted;
  final int artifactDiskReclaimedBytes;
  final int totalSessions;
  final List<String> inventory;
  final List<String> warnings;
  final List<MaintenanceAction> actions;

  const new({
    required this.mode,
    this.sessionsArchived = 0,
    this.sessionsDeleted = 0,
    this.artifactsDeleted = 0,
    this.artifactDiskReclaimedBytes = 0,
    this.totalSessions = 0,
    this.inventory = const [],
    this.warnings = const [],
    this.actions = const [],
  });

  /// Empty report for a given mode.
  new empty(this.mode)
    : sessionsArchived = 0,
      sessionsDeleted = 0,
      artifactsDeleted = 0,
      artifactDiskReclaimedBytes = 0,
      totalSessions = 0,
      inventory = const [],
      warnings = const [],
      actions = const [];
}

/// Executes the session maintenance pipeline.
///
/// Pipeline order: prune stale -> count cap -> cron retention ->
/// artifact retention. Protected sessions (main, active turn, active channel,
/// active cron) are never pruned.
class SessionMaintenanceService {
  final SessionService sessions;
  final SessionMaintenanceConfig config;
  final Set<String> activeChannelKeys;
  final Set<String> activeJobIds;
  final ScheduleService? scheduler;
  final ScheduleFires? fires;
  Set<String> _openKeys = {};
  Set<String> _busy = {};
  final bool Function(String sessionId)? isSessionActive;

  final DatabaseBackend? backend;
  final TaskService? taskService;
  final int artifactRetentionDays;
  final String? dataDir;
  final ConversationInboxService? inbox;

  new({
    required this.sessions,
    required this.config,
    required this.activeChannelKeys,
    required this.activeJobIds,
    this.scheduler,
    this.fires,
    this.isSessionActive,
    this.backend,
    this.taskService,
    this.artifactRetentionDays = 0,
    this.dataDir,
    this.inbox,
  });

  /// Runs the full maintenance pipeline.
  ///
  /// [modeOverride] allows CLI to force warn/enforce regardless of config.
  Future<MaintenanceReport> run({MaintenanceMode? modeOverride}) {
    if (backend case PostgresBackend(writer: final owner?)) {
      return owner.admit(() => _maintain(modeOverride));
    }
    return _maintain(modeOverride);
  }

  Future<MaintenanceReport> _maintain(MaintenanceMode? modeOverride) async {
    _openKeys = await (scheduler?.fires ?? fires)?.protectedKeys() ?? {};
    if (backend case final db?) _busy = (await TurnStateStore.postgres(db).getAll()).keys.toSet();
    final mode = modeOverride ?? config.mode;
    final isEnforce = mode == MaintenanceMode.enforce;

    var archived = 0;
    var deleted = 0;
    var artifactsDeleted = 0;
    var artifactDiskReclaimed = 0;
    final warnings = <String>[];
    final actions = <MaintenanceAction>[];

    if (isEnforce) await inbox?.autoSettleIdleSessions();

    // Stage 1: Prune stale sessions
    final pruneResult = await _pruneStale(isEnforce);
    archived += pruneResult.archived;
    warnings.addAll(pruneResult.warnings);
    actions.addAll(pruneResult.actions);

    // Stage 2: Count cap
    final capResult = await _enforceCountCap(isEnforce, actions);
    archived += capResult.archived;
    warnings.addAll(capResult.warnings);
    actions.addAll(capResult.actions);

    // Stage 3: Cron retention
    final cronResult = await _cleanCronSessions(isEnforce, actions);
    deleted += cronResult.deleted;
    warnings.addAll(cronResult.warnings);
    actions.addAll(cronResult.actions);

    // Stage 4: Artifact retention
    final artifactResult = await _cleanTaskArtifacts(isEnforce);
    artifactsDeleted += artifactResult.deletedArtifacts;
    artifactDiskReclaimed += artifactResult.reclaimedBytes;
    warnings.addAll(artifactResult.warnings);
    actions.addAll(artifactResult.actions);

    // Final counts
    final allSessions = await sessions.listSessions(types: SessionType.values);

    final stores = <String>[
      'Sessions: archived=$archived, expired=$deleted, retained archives=${allSessions.where((s) => s.type == SessionType.archive).length}',
      'Task artifacts: removed=${actions.where((a) => a.reason == 'artifact_retention' && a.applied).length} metadata rows=$artifactsDeleted; ${isEnforce ? 'unlinked' : 'planned'}=${formatByteSize(artifactDiskReclaimed)}',
    ];
    if (backend case final db?) {
      await _inventory(db, isEnforce, stores, warnings);
    }
    return MaintenanceReport(
      inventory: stores,
      mode: mode,
      sessionsArchived: archived,
      sessionsDeleted: deleted,
      artifactsDeleted: artifactsDeleted,
      artifactDiskReclaimedBytes: artifactDiskReclaimed,
      totalSessions: allSessions.length,
      warnings: warnings,
      actions: actions,
    );
  }

  Future<void> _inventory(DatabaseBackend db, bool enforce, List<String> stores, List<String> warnings) async {
    final sizes = {
      for (final row in await db.query("""SELECT relname,pg_total_relation_size(oid) AS bytes
        FROM pg_class WHERE relnamespace=current_schema()::regnamespace AND relkind='r'"""))
        row['relname'] as String: row['bytes'] as int,
    };
    String footprint(List<String> tables) {
      if (!tables.every(sizes.containsKey)) {
        warnings.add('PostgreSQL: incomplete size inventory');
        return 'unavailable';
      }
      return formatByteSize(tables.fold<int>(0, (n, t) => n + sizes[t]!));
    }

    final payloads = await EvidenceStore(db).retentionCounts();
    stores.addAll([
      'PostgreSQL: ${footprint(sizes.keys.toList())} allocated (tables and indexes including reusable pages)',
      'Originals: ${footprint(['sessions', 'messages', 'conversation_work', 'conversation_records', 'conversation_artifacts', 'conversation_findings'])} retained including archives',
      'Evidence: ${footprint(['evidence_records'])} retained, withdrawn bodies=${payloads.withdrawn}, purged=${payloads.purged}',
      'Lexical: ${footprint(['conversation_chunks', 'memory_chunks', 'evidence_chunks'])} derived',
      if (sizes.containsKey('conversation_vectors'))
        'Vectors: ${footprint(['conversation_vectors', 'memory_vectors', 'evidence_vectors'])} derived'
      else
        'Vectors: disabled',
      'SQL history: ${footprint(['task_events', 'workflow_runs', 'turns', 'review_feedback'])} retained; Usage: ${footprint(['usage_events'])} retained',
      'Protected approvals: ${(await db.query("SELECT count(*) AS n FROM review_operations WHERE status='pending'")).single['n']} pending',
      'Workspace, published decisions, external sources: independently retained, verify separately',
      'Backups, snapshots and WAL: external, confirm expiry separately',
    ]);
    if (dataDir == null) return;
    final root = Directory(dataDir!);
    try {
      final audit = await AuditLogReader(dataDir: root.path).partitions();
      var bytes = 0;
      for (final file in audit) {
        bytes += await file.length();
      }
      stores.add('Audit: ${audit.length} partitions, ${formatByteSize(bytes)}, scheduled age policy');
    } on FileSystemException {
      warnings.add('Audit: unavailable');
    }
    final volume = PostgresInstallation(root).attachments;
    final installation = (await db.query('SELECT installation_id FROM dartclaw_schema')).single['installation_id'];
    if (await FileSystemEntity.type(volume.path, followLinks: false) != FileSystemEntityType.directory ||
        await PostgresInstallation(volume).readIdentity() != installation ||
        !Platform.isWindows && (await volume.stat()).mode & 0x1ff != 0x1c0) {
      warnings.add('Attachments: unavailable, removal incomplete');
      return;
    }
    var remaining = 0, protected = 0, pending = 0, removed = 0;
    try {
      final files = await db.query("SELECT id,stage FROM attachment_files WHERE stage<>'removed'");
      final owner = enforce && db is PostgresBackend ? PostgresAttachments(db) : null;
      var planned = 0;
      for (final row in files) {
        final id = row['id'] as String;
        final stage = row['stage'];
        if (stage == 'retired') planned++;
        if (stage == 'retired' && owner != null) {
          try {
            if (await owner.collect(id)) {
              removed++;
              continue;
            }
          } on FileSystemException {
            /* The owner keeps the dispatched operation pending. */
          } on StateError {
            /* An unverifiable copy stays held. */
          }
        }
        if (stage == 'ready') {
          protected++;
        } else if (stage != 'retired' || enforce) {
          pending++;
        }
      }
      final marker = PostgresInstallation(volume).marker.path;
      await for (final file in volume.list(followLinks: false)) {
        if (file is File && file.path != marker) remaining += await file.length();
      }
      stores.add(
        'Attachments: ${formatByteSize(remaining)} remaining, eligible=$planned, protected=$protected, pending=$pending, removed=$removed',
      );
      if (pending > 0) warnings.add('Attachment removal incomplete. Inspect unresolved operations before retry.');
    } on FileSystemException {
      warnings.add('Attachments: unavailable, removal incomplete');
    }
  }

  bool _isProtected(Session s) {
    if (_busy.contains(s.id) || (isSessionActive?.call(s.id) ?? false)) return true;
    if (s.type == SessionType.main) return true;
    if (s.type == SessionType.channel) {
      return s.channelKey != null && activeChannelKeys.contains(s.channelKey);
    }
    if (_openKeys.contains(s.channelKey)) return true;
    if (s.type == SessionType.cron) {
      if (s.channelKey == null) return false;
      final jobId = _extractJobId(s.channelKey!);
      return jobId != null && (scheduler?.activeJobIds ?? activeJobIds).contains(jobId);
    }
    if (s.type == SessionType.task) return true;
    return false;
  }

  String? _extractJobId(String channelKey) {
    try {
      final key = SessionKey.parse(channelKey);
      if (key.scope == 'cron') {
        return Uri.decodeComponent(key.identifiers);
      }
    } catch (e) {
      _log.fine('Failed to parse session key for job extraction: $e');
    }
    return null;
  }

  Future<_StageResult> _pruneStale(bool isEnforce) async {
    if (config.pruneAfterDays == 0) return _StageResult.empty();

    final cutoff = DateTime.now().subtract(Duration(days: config.pruneAfterDays));
    final allSessions = await sessions.listSessions(types: SessionType.values);
    final actions = <MaintenanceAction>[];
    final warnings = <String>[];
    var archived = 0;

    for (final s in allSessions) {
      if (s.type == SessionType.archive || !s.retention.isDurable) continue;
      if (s.type == SessionType.task || (s.type == SessionType.cron && config.cronRetentionHours > 0)) continue;
      if (_isProtected(s)) continue;
      if (s.updatedAt.isAfter(cutoff)) continue;

      var applied = false;
      if (isEnforce) {
        try {
          await sessions.updateSessionType(s.id, SessionType.archive);
          archived++;
          applied = true;
        } catch (e) {
          warnings.add('Failed to archive session ${s.id}');
        }
      }
      actions.add(MaintenanceAction(sessionId: s.id, actionType: 'archive', reason: 'stale', applied: applied));
    }

    return _StageResult(archived: archived, warnings: warnings, actions: actions);
  }

  Future<List<Session>> _sessionView(bool isEnforce, List<MaintenanceAction> previous) async {
    final stored = await sessions.listSessions(types: SessionType.values);
    if (isEnforce || previous.isEmpty) return stored;
    final archived = previous.map((action) => action.sessionId).toSet();
    return stored.where((s) => !archived.contains(s.id)).toList();
  }

  Future<_StageResult> _enforceCountCap(bool isEnforce, List<MaintenanceAction> previous) async {
    if (config.maxSessions == 0) return _StageResult.empty();

    final allSessions = await _sessionView(isEnforce, previous);
    final activeSessions = allSessions
        .where(
          (s) =>
              s.type != SessionType.archive &&
              (s.type != SessionType.cron || config.cronRetentionHours == 0) &&
              s.retention.isDurable &&
              !_isProtected(s),
        )
        .toList();

    if (activeSessions.length <= config.maxSessions) return _StageResult.empty();

    // Sort oldest first (updatedAt ascending)
    activeSessions.sort((a, b) => a.updatedAt.compareTo(b.updatedAt));

    final excess = activeSessions.length - config.maxSessions;
    final toArchive = activeSessions.take(excess);
    final actions = <MaintenanceAction>[];
    final warnings = <String>[];
    var archived = 0;

    for (final s in toArchive) {
      var applied = false;
      if (isEnforce) {
        try {
          await sessions.updateSessionType(s.id, SessionType.archive);
          archived++;
          applied = true;
        } catch (e) {
          warnings.add('Failed to archive session ${s.id}');
        }
      }
      actions.add(MaintenanceAction(sessionId: s.id, actionType: 'archive', reason: 'count_cap', applied: applied));
    }

    return _StageResult(archived: archived, warnings: warnings, actions: actions);
  }

  Future<_StageResult> _cleanCronSessions(bool isEnforce, List<MaintenanceAction> previous) async {
    if (config.cronRetentionHours == 0) return _StageResult.empty();

    final cutoff = DateTime.now().subtract(Duration(hours: config.cronRetentionHours));
    final cronSessions = (await _sessionView(isEnforce, previous)).where((session) => session.type == SessionType.cron);
    final actions = <MaintenanceAction>[];
    final warnings = <String>[];
    var deleted = 0;

    for (final s in cronSessions) {
      if (s.updatedAt.isAfter(cutoff) || _isProtected(s)) continue;

      var applied = false;
      if (isEnforce) {
        try {
          applied = await sessions.expireCron(s, protect: _isProtected) > 0;
          if (applied) deleted++;
        } catch (e) {
          warnings.add('Failed to delete cron session ${s.id}');
        }
      }
      actions.add(MaintenanceAction(sessionId: s.id, actionType: 'delete', reason: 'cron_retention', applied: applied));
    }

    return _StageResult(deleted: deleted, warnings: warnings, actions: actions);
  }

  Future<_ArtifactResult> _cleanTaskArtifacts(bool isEnforce) async {
    final tasks = taskService;
    if (artifactRetentionDays <= 0 || tasks == null) return _ArtifactResult.empty();
    if (dataDir == null || dataDir!.isEmpty) {
      return const _ArtifactResult(warnings: ['Artifact retention skipped: dataDir is not configured']);
    }

    final cutoff = DateTime.now().subtract(Duration(days: artifactRetentionDays));
    final warnings = <String>[];
    final actions = <MaintenanceAction>[];
    var deletedArtifacts = 0;
    var reclaimedBytes = 0;
    final retired = await tasks.effects?.retiredArtifacts(cutoff) ?? {};
    bool eligible(Task t) =>
        t.status.terminal && t.status != TaskStatus.failed && t.completedAt?.isBefore(cutoff) == true;
    final candidates = {
      for (final item in await tasks.summaries())
        if (eligible(item)) item.id: item,
    };
    final targets = {...retired.keys, ...candidates.keys};
    final root = Directory(dataDir!);
    for (final id in targets) {
      try {
        if (id == '.' || id == '..' || id.isEmpty || p.basename(id) != id || id.contains(r'\')) {
          throw StateError('Unsafe task path');
        }
        if (candidates[id] case final task?) {
          if (retired.containsKey(id)) continue;
          await tasks.requireArtifactRelease(task);
        }
        final directory = Directory(p.join(dataDir!, 'tasks', id, 'artifacts'));
        final artifacts = await tasks.listArtifacts(id);
        final kind = await FileSystemEntity.type(directory.path, followLinks: false);
        if (kind == FileSystemEntityType.notFound && artifacts.isEmpty) {
          if (isEnforce && retired[id] != null) await tasks.effects!.finishRetirement(retired[id]!);
          continue;
        }
        var bytes = 0;
        final expectedPath = p.join(root.resolveSymbolicLinksSync(), 'tasks', id, 'artifacts');
        void verifyDirectory() {
          if (directory.resolveSymbolicLinksSync() != expectedPath) {
            throw StateError('Outside managed directory');
          }
        }

        if (kind != FileSystemEntityType.notFound) {
          if (kind != FileSystemEntityType.directory) throw StateError('Unsafe directory');
          verifyDirectory();
          for (final item in directory.listSync(recursive: true, followLinks: false)) {
            if (item is File) bytes += item.lengthSync();
          }
        }
        if (isEnforce) {
          for (final item in artifacts) {
            await tasks.deleteArtifact(item.id);
          }
          if (kind == FileSystemEntityType.directory) {
            PostgresInterlock.current?.checkAdmission();
            // Metadata removal awaited SQL. A parent may now redirect to an independent copy.
            verifyDirectory();
            directory.deleteSync(recursive: true);
            reclaimedBytes += bytes;
          }
          if (retired[id] case final receipt?) await tasks.effects!.finishRetirement(receipt);
          deletedArtifacts += artifacts.length;
        } else {
          reclaimedBytes += bytes;
        }
        actions.add(
          MaintenanceAction(sessionId: id, actionType: 'delete', reason: 'artifact_retention', applied: isEnforce),
        );
      } catch (error) {
        warnings.add('Artifact cleanup incomplete for task $id');
        _log.fine('Artifact cleanup blocked', error);
        actions.add(
          MaintenanceAction(sessionId: id, actionType: 'delete', reason: 'artifact_retention', applied: false),
        );
      }
    }

    return _ArtifactResult(
      deletedArtifacts: deletedArtifacts,
      reclaimedBytes: reclaimedBytes,
      warnings: warnings,
      actions: actions,
    );
  }
}

class _StageResult {
  final int archived;
  final int deleted;
  final List<String> warnings;
  final List<MaintenanceAction> actions;

  new({this.archived = 0, this.deleted = 0, this.warnings = const [], this.actions = const []});

  factory empty() => _StageResult();
}

class _ArtifactResult {
  final int deletedArtifacts;
  final int reclaimedBytes;
  final List<String> warnings;
  final List<MaintenanceAction> actions;

  const new({this.deletedArtifacts = 0, this.reclaimedBytes = 0, this.warnings = const [], this.actions = const []});

  factory empty() => const _ArtifactResult();
}
