import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart' show PubSubHealthReporter;
import 'package:dartclaw_slack/dartclaw_slack.dart' show SlackHealthReporter;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import '../observability/usage_tracker.dart';
import '../version.dart';
import 'content_guard_monitor.dart';

/// The one projection of [WorkerState] onto a health string, for the health
/// endpoint and the web status page alike.
///
/// Every value is named: a wildcard arm would report a future state as healthy
/// with nothing to notice it, and this projection is what an operator's probe
/// reads. A new [WorkerState] must fail to compile here until it is classified.
String healthStatusForWorkerState(WorkerState? state) => switch (state) {
  WorkerState.stopped => 'unhealthy',
  WorkerState.crashed || null => 'degraded',
  WorkerState.idle || WorkerState.busy => 'healthy',
};

const _badgeVariants = {'healthy': 'success', 'degraded': 'warning', 'unhealthy': 'error'};

/// The badge variant every surface renders a [healthStatusForWorkerState] word
/// as. A word outside that vocabulary takes the error variant, since a status
/// no consumer here produced is not evidence of health.
String healthStatusBadgeVariant(String status) => _badgeVariants[status] ?? 'error';

/// Collects runtime health metrics: uptime, worker state, session count, artifact disk usage.
class HealthService {
  static final _log = Logger('HealthService');
  static const _cacheTtl = Duration(seconds: 60);

  final AgentHarness _worker;
  final Future<int> Function()? _countSessions;
  final String _tasksDir;
  final UsageTracker? _usageTracker;
  PubSubHealthReporter? _pubsubReporter;
  SlackHealthReporter? _slackReporter;
  ContentGuardMonitor? _contentGuardMonitor;
  final DateTime _startedAt;

  int _cachedSessionCount = 0;
  int _cachedArtifactDiskBytes = 0;
  DateTime _cacheExpiry = DateTime.fromMillisecondsSinceEpoch(0);

  new({
    required AgentHarness worker,
    Future<int> Function()? countSessions,
    required String tasksDir,
    UsageTracker? usageTracker,
    PubSubHealthReporter? pubsubReporter,
    DateTime? startedAt,
  }) : _worker = worker,
       _countSessions = countSessions,
       _tasksDir = tasksDir,
       _usageTracker = usageTracker,
       _pubsubReporter = pubsubReporter,
       _startedAt = startedAt ?? DateTime.now();

  /// Sets the Pub/Sub health reporter (late injection for wiring order).
  set pubsubReporter(PubSubHealthReporter? reporter) => _pubsubReporter = reporter;

  /// Sets the Slack health reporter (late injection for wiring order).
  set slackReporter(SlackHealthReporter? reporter) => _slackReporter = reporter;

  /// Sets the content guard's monitor, whose row [getStatus] serves under
  /// `content_guard`; null while the guard is disabled, and then the key is absent.
  set contentGuardMonitor(ContentGuardMonitor? monitor) => _contentGuardMonitor = monitor;

  /// Returns the current Pub/Sub health status, or null if not configured.
  Map<String, dynamic>? get pubsubHealth => _pubsubReporter?.status;

  Future<Map<String, dynamic>> getStatus({bool includeUsage = true}) async {
    await _refreshCacheIfNeeded();

    final status = healthStatusForWorkerState(_worker.state);

    final result = <String, dynamic>{
      'status': status,
      'uptime_s': DateTime.now().difference(_startedAt).inSeconds,
      'worker_state': _worker.state.name,
      'session_count': _cachedSessionCount,
      'artifact_disk_bytes': _cachedArtifactDiskBytes,
      'version': dartclawVersion,
    };

    final tracker = _usageTracker;
    if (includeUsage && tracker != null) {
      try {
        final daily = await tracker.dailySummary();
        if (daily != null) result['daily_usage'] = daily;
      } catch (e) {
        _log.fine('Daily usage summary unavailable: $e');
      }
    }

    final pubsubReporter = _pubsubReporter;
    if (pubsubReporter != null) {
      result['pubsub'] = pubsubReporter.status;
    }

    final slackReporter = _slackReporter;
    if (slackReporter != null) {
      result['slack'] = slackReporter.status;
    }

    final contentGuardMonitor = _contentGuardMonitor;
    if (contentGuardMonitor != null) {
      result['content_guard'] = contentGuardMonitor.status;
    }

    return result;
  }

  Future<void> _refreshCacheIfNeeded() async {
    final now = DateTime.now();
    if (now.isBefore(_cacheExpiry)) return;

    if (_countSessions case final count?) {
      try {
        // A public readiness probe must not wait behind a stalled writer transaction.
        _cachedSessionCount = await count().timeout(const Duration(milliseconds: 500));
      } catch (error) {
        // Keep diagnostics available while a recovering writer fences ordinary reads.
        _log.fine('Session count unavailable: $error');
      }
    }
    _cachedArtifactDiskBytes = _artifactDiskBytes();
    _cacheExpiry = now.add(_cacheTtl);
  }

  int _artifactDiskBytes() {
    try {
      final tasksDir = Directory(_tasksDir);
      if (!tasksDir.existsSync()) return 0;

      var total = 0;
      for (final entity in tasksDir.listSync(followLinks: false)) {
        if (entity is! Directory) continue;

        final artifactsDir = Directory(p.join(entity.path, 'artifacts'));
        if (!artifactsDir.existsSync()) continue;

        for (final artifactEntity in artifactsDir.listSync(recursive: true, followLinks: false)) {
          if (artifactEntity is File) {
            total += artifactEntity.statSync().size;
          }
        }
      }
      return total;
    } catch (e) {
      _log.fine('Failed to compute artifact disk bytes: $e');
      return 0;
    }
  }
}
