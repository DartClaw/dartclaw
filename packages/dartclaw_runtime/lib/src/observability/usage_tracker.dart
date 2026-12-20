import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart' show visibleForTesting;
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

// ---------------------------------------------------------------------------
// UsageEvent
// ---------------------------------------------------------------------------

/// A single LLM usage event with agent attribution.
class UsageEvent {
  final DateTime timestamp;
  final String sessionId;
  final String agentName; // 'main' | 'search' | 'cron:<jobId>'
  final int inputTokens;
  final int outputTokens;
  final bool tokenUsageComplete;
  final int durationMs;

  const new({
    required this.timestamp,
    required this.sessionId,
    required this.agentName,
    required this.inputTokens,
    required this.outputTokens,
    this.tokenUsageComplete = false,
    required this.durationMs,
  });

  Map<String, dynamic> toJson() => {
    'timestamp': timestamp.toIso8601String(),
    'session_id': sessionId,
    'agent_name': agentName,
    'input_tokens': inputTokens,
    'output_tokens': outputTokens,
    'token_usage_complete': tokenUsageComplete,
    'duration_ms': durationMs,
  };
}

// ---------------------------------------------------------------------------
// UsageTracker
// ---------------------------------------------------------------------------

/// Appends [UsageEvent] records to `usage.jsonl` and maintains daily KV
/// aggregates with per-agent token breakdowns.
///
/// Recording logs failures independently. Budget reads and marker writes propagate them.
class UsageTracker {
  static final _log = Logger('UsageTracker');
  static var _timezoneDataInitialized = false;

  final _lock = RepoLock();
  final String dataDir;
  final KvService? _kv;
  final int? budgetWarningTokens;
  final int maxFileSizeBytes;

  /// The zone whose calendar day bounds a daily aggregate: `UTC`, `GMT`, `UTC+N`, `UTC-N`, or an IANA name.
  /// An unrecognized value falls back to UTC with one warning.
  final String timezone;

  new({
    required this.dataDir,
    KvService? kv,
    this.budgetWarningTokens,
    this.maxFileSizeBytes = 10 * 1024 * 1024,
    this.timezone = 'UTC',
  }) : _kv = kv;

  String get usageFilePath => '$dataDir/usage.jsonl';

  /// Keeps a daily budget evaluation and its warning claim together with
  /// respect to other checks, usage writes and rotation in this data directory.
  Future<T> withUsageLock<T>(Future<T> Function() action) => _lock.acquire(usageFilePath, action);

  /// Waits for queued turn records before shutdown closes the KV store.
  Future<void> drain() => withUsageLock(() => Future<void>.value());

  /// Records a usage event: appends to JSONL, updates daily KV aggregate,
  /// checks file rotation and budget warning.
  Future<void> record(UsageEvent event) => withUsageLock(() async {
    try {
      await _appendEvent(event);
    } catch (e) {
      _log.warning('Failed to append usage event: $e');
    }

    try {
      await _updateDailyAggregate(event);
    } catch (e) {
      _log.warning('Failed to update daily aggregate: $e');
    }

    try {
      await _rotateIfNeeded();
    } catch (e) {
      _log.warning('Failed to rotate usage file: $e');
    }

    try {
      await _checkBudgetWarning(event.timestamp);
    } catch (e) {
      _log.warning('Failed to check budget warning: $e');
    }
  });

  /// Returns today's daily usage aggregate from KV, or null if unavailable.
  Future<Map<String, dynamic>?> dailySummary() => dailySummaryForDate(dailyKeyFor(DateTime.now()));

  /// Returns the daily usage aggregate for the given [dateKey].
  ///
  /// The [dateKey] format matches [dailyKeyFor] output: `usage_daily:YYYY-MM-DD`.
  /// Returns null if no data exists for that date or KV is unavailable.
  Future<Map<String, dynamic>?> dailySummaryForDate(String dateKey) => withUsageLock(() async {
    final kv = _kv;
    if (kv == null) return null;
    final raw = await kv.get(dateKey);
    if (raw == null) return null;
    return jsonDecode(raw) as Map<String, dynamic>;
  });

  /// Returns `true` when the daily aggregate already recorded a posted
  /// budget warning for [dateKey].
  Future<bool> hasBudgetWarningPosted(String dateKey) async {
    final summary = await dailySummaryForDate(dateKey);
    return summary?['budget_warning_posted_at'] is String;
  }

  /// Marks the daily aggregate for [dateKey] as having posted its budget warning.
  ///
  /// The marker lives alongside the persisted daily token totals so the
  /// once-per-day warning semantics survive process restarts.
  Future<void> markBudgetWarningPosted(String dateKey, {DateTime? timestamp}) => withUsageLock(() async {
    final kv = _kv;
    if (kv == null) return;

    final summary = await dailySummaryForDate(dateKey) ?? _emptyAggregate();
    if (summary['budget_warning_posted_at'] is String) {
      return;
    }

    summary['budget_warning_posted_at'] = (timestamp ?? DateTime.now()).toIso8601String();
    await kv.set(dateKey, jsonEncode(summary));
  });

  // ---------------------------------------------------------------------------
  // Internal
  // ---------------------------------------------------------------------------

  Future<void> _appendEvent(UsageEvent event) async {
    final file = File(usageFilePath);
    final dir = file.parent;
    if (!dir.existsSync()) await dir.create(recursive: true);
    final line = jsonEncode(event.toJson());
    await file.writeAsString('$line\n', mode: FileMode.append);
  }

  static Map<String, dynamic> _emptyAggregate() => {
    'total_input_tokens': 0,
    'total_output_tokens': 0,
    'token_usage_complete': true,
    'by_agent': <String, dynamic>{},
  };

  Future<void> _updateDailyAggregate(UsageEvent event) async {
    final kv = _kv;
    if (kv == null) return;

    final key = dailyKeyFor(event.timestamp);
    final aggregate = await dailySummaryForDate(key) ?? _emptyAggregate();

    aggregate['total_input_tokens'] = (aggregate['total_input_tokens'] as int) + event.inputTokens;
    aggregate['total_output_tokens'] = (aggregate['total_output_tokens'] as int) + event.outputTokens;
    aggregate['token_usage_complete'] = aggregate['token_usage_complete'] == true && event.tokenUsageComplete;

    final byAgent = aggregate['by_agent'] as Map<String, dynamic>;
    final agentData = byAgent[event.agentName] as Map<String, dynamic>? ?? {'input': 0, 'output': 0, 'turns': 0};

    agentData['input'] = (agentData['input'] as int) + event.inputTokens;
    agentData['output'] = (agentData['output'] as int) + event.outputTokens;
    agentData['turns'] = (agentData['turns'] as int) + 1;
    byAgent[event.agentName] = agentData;

    await kv.set(key, jsonEncode(aggregate));
  }

  Future<void> _rotateIfNeeded() async {
    final file = File(usageFilePath);
    if (!file.existsSync()) return;

    final size = await file.length();
    if (size <= maxFileSizeBytes) return;

    final backup = File('$usageFilePath.1');
    if (backup.existsSync()) await backup.delete();
    await file.rename(backup.path);
    _log.info('Rotated usage.jsonl (${size ~/ 1024}KB) -> usage.jsonl.1');
  }

  Future<void> _checkBudgetWarning(DateTime timestamp) async {
    final threshold = budgetWarningTokens;
    if (threshold == null) return;

    final aggregate = await dailySummaryForDate(dailyKeyFor(timestamp));
    if (aggregate == null) return;
    final totalInput = aggregate['total_input_tokens'] as int;
    final totalOutput = aggregate['total_output_tokens'] as int;
    final totalTokens = totalInput + totalOutput;

    if (totalTokens >= threshold) {
      _log.warning(
        'Daily token budget warning: $totalTokens tokens used '
        '(threshold: $threshold)',
      );
    }
  }

  /// The KV key of the daily aggregate [timestamp] falls in: `usage_daily:YYYY-MM-DD` of its date in [timezone].
  ///
  /// The one day boundary for writers and readers of the aggregates, so a budget reads the day usage was recorded in.
  String dailyKeyFor(DateTime timestamp) {
    final utc = timestamp.toUtc();
    final location = _location;
    return dateKeyForTime(location == null ? utc.add(_fixedOffset) : tz.TZDateTime.from(utc, location));
  }

  /// Formats the calendar date of [localTime] as a daily aggregate key.
  @visibleForTesting
  static String dateKeyForTime(DateTime localTime) {
    final m = localTime.month.toString().padLeft(2, '0');
    final d = localTime.day.toString().padLeft(2, '0');
    return 'usage_daily:${localTime.year}-$m-$d';
  }

  // Resolved on first use, so a tracker whose aggregates nobody keys never warns about its zone.
  late final tz.Location? _location = _resolveIanaLocation(timezone);
  late final Duration _fixedOffset = _resolveFixedOffset(timezone) ?? _unrecognizedTimezone();

  Duration _unrecognizedTimezone() {
    _log.warning(
      'Unrecognized timezone "$timezone" — falling back to UTC. '
      'Supported formats: UTC, UTC+N, UTC-N, or IANA timezone names',
    );
    return Duration.zero;
  }

  static Duration? _resolveFixedOffset(String timezone) {
    final normalized = timezone.trim().toUpperCase();
    if (normalized == 'UTC' || normalized == 'GMT') return Duration.zero;
    final match = RegExp(r'^UTC([+-])(\d{1,2})$').firstMatch(normalized);
    if (match == null) return null;
    final sign = match.group(1) == '+' ? 1 : -1;
    return Duration(hours: sign * int.parse(match.group(2)!));
  }

  static tz.Location? _resolveIanaLocation(String timezone) {
    final value = timezone.trim();
    if (value.isEmpty || !value.contains('/')) return null;
    try {
      if (!_timezoneDataInitialized) {
        tzdata.initializeTimeZones();
        _timezoneDataInitialized = true;
      }
      return tz.getLocation(value);
    } on tz.LocationNotFoundException {
      return null;
    }
  }
}
