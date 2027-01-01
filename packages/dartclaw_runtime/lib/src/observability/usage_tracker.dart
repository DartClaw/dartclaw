import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart' show visibleForTesting;
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import '../governance/budget_engine.dart';

const dailyWarningThreshold = 0.8;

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
}

// ---------------------------------------------------------------------------
// UsageTracker
// ---------------------------------------------------------------------------

/// Hosted attempts settle against their admission. Standalone callers add to the daily totals alone.
///
/// Recording logs failures independently. Budget reads and marker writes propagate them.
class UsageTracker {
  static final _log = Logger('UsageTracker');
  static var _timezoneDataInitialized = false;

  final _lock = RepoLock();
  final String dataDir;
  final KvService? _kv;
  final int? dailyTokens;
  bool get hosted => _kv?.backend != null;

  /// The zone whose calendar day bounds a daily aggregate: `UTC`, `GMT`, `UTC+N`, `UTC-N`, or an IANA name.
  /// An unrecognized value falls back to UTC with one warning.
  final String timezone;

  new({required this.dataDir, KvService? kv, this.dailyTokens, this.timezone = 'UTC'}) : _kv = kv;

  /// Keeps a daily budget evaluation and its warning claim together with
  /// respect to other checks and usage writes in this data directory.
  Future<T> withUsageLock<T>(Future<T> Function() action) => _lock.acquire('$dataDir/usage', action);

  /// The hosted writer commits a warning reservation before any publication.
  Future<T> budgetTransaction<T>(Future<T> Function() action) =>
      _kv?.backend?.transaction((_) => action()) ?? withUsageLock(action);

  /// Preserve the local day, attribution and lifetime that actually admitted the call.
  /// A missing reading is a gap until the original identity settles.
  Future<Map<String, dynamic>?> admit(
    String id, {
    required DateTime timestamp,
    required String? sessionId,
    required String agentName,
    required String provider,
    bool evidence = false,
  }) async {
    final kv = _kv;
    final db = kv?.backend;
    if (db == null) return null;
    final day = dailyKeyFor(timestamp);
    return db.transaction((tx) async {
      final total = await dailySummaryForDate(day) ?? _emptyAggregate();
      await tx.execute(
        '''INSERT INTO usage_events (id,admitted_at,day_key,session_id,agent,provider,evidence)
        VALUES (?,?,?,?,?,?,?)''',
        [id, timestamp.toUtc().toIso8601String(), day, sessionId, agentName, provider, evidence ? 1 : 0],
      );
      _pending(total, 1);
      await kv!.set(day, jsonEncode(total));
      if (sessionId == null) return null;
      final key = 'session_cost:$sessionId';
      final before = await _read(key) ?? <String, dynamic>{};
      final session = {...before};
      _pending(session, 1);
      if (!evidence) session['pending_accounting_turn_id'] = id;
      await kv.set(key, jsonEncode(session));
      return before;
    });
  }

  /// A null reading leaves the admitted attempt unresolved. It never authorizes provider replay.
  Future<Map<String, dynamic>?> reading(String id) async {
    final row = (await _kv!.backend!.query('SELECT reading FROM usage_events WHERE id=?', [id])).single;
    return row['reading'] == null ? null : jsonDecode(row['reading']! as String) as Map<String, dynamic>;
  }

  static void _pending(Map<String, dynamic> data, int delta) {
    final remaining = (data['missing_attempts'] as int? ?? 0) + delta;
    data['missing_attempts'] = remaining;
    data['token_usage_complete'] =
        remaining == 0 && data['partial_attempts'] == null && data['estimated_attempts'] == null;
  }

  Future<void> _settle(String id, UsageEvent event, TurnResult result, bool estimated, bool reportsCost) async {
    final db = _kv!.backend!;
    final reading = {
      'input_tokens': event.inputTokens,
      'output_tokens': event.outputTokens,
      'cache_read_tokens': result.cacheReadTokens,
      'cache_write_tokens': result.cacheWriteTokens,
      'token_usage_complete': event.tokenUsageComplete && !estimated,
      'estimated': estimated,
      'duration_ms': event.durationMs,
      if (reportsCost) 'estimated_cost_usd': result.costUsd,
    };
    await db.transaction((tx) async {
      final rows = await tx.query(
        '''UPDATE usage_events SET reading=? WHERE id=? AND reading IS NULL
        RETURNING day_key,session_id,agent,provider,evidence''',
        [jsonEncode(reading), id],
      );
      if (rows.isEmpty) {
        if (await this.reading(id) == null) throw StateError('Unknown usage attempt');
        return;
      }
      final row = rows.single;
      final key = row['day_key']! as String;
      void settle(Map<String, dynamic> data) {
        if (estimated || !event.tokenUsageComplete) {
          final status = estimated ? 'estimated_attempts' : 'partial_attempts';
          data[status] = (data[status] as int? ?? 0) + 1;
        }
        _pending(data, -1);
      }

      final aggregate = (await dailySummaryForDate(key))!;
      settle(aggregate);
      _addReading(aggregate, event, row['agent']! as String);
      final limit = dailyTokens;
      final used = (aggregate['total_input_tokens'] as int) + (aggregate['total_output_tokens'] as int);
      if (limit != null &&
          limit > 0 &&
          budgetRatio(used, limit) >= dailyWarningThreshold &&
          aggregate['budget_warning_posted_at'] == null) {
        aggregate['warning_attempt_id'] ??= id;
      }
      await _kv.set(key, jsonEncode(aggregate));
      if (row['session_id'] case final String sessionId) {
        final data = (await _read('session_cost:$sessionId'))!;
        settle(data);
        await writeSessionCost(
          _kv,
          sessionId,
          id,
          result,
          row['provider']! as String,
          data,
          reportsCost: reportsCost,
          evidence: row['evidence'] == 1,
        );
      }
    });
  }

  static Future<void> writeSessionCost(
    KvService kv,
    String sessionId,
    String turnId,
    TurnResult result,
    String provider,
    Map<String, dynamic>? before, {
    required bool reportsCost,
    bool evidence = false,
  }) async {
    final key = 'session_cost:$sessionId';
    final costData = <String, dynamic>{...?before};
    void add(String key, int increment) {
      costData[key] = ((costData[key] as num?)?.toInt() ?? 0) + increment;
    }

    final inputTokens = result.inputTokens;
    final outputTokens = result.outputTokens;
    final cacheReadTokens = result.cacheReadTokens;
    final cacheWriteTokens = result.cacheWriteTokens;
    final reportedCostUsd = reportsCost ? result.costUsd : null;
    final existingProvider = switch (costData['provider']) {
      final String value when value.trim().isNotEmpty => value,
      _ => null,
    };
    final effectiveDelta = computeEffectiveTokens(
      inputTokens: inputTokens,
      outputTokens: outputTokens,
      cacheReadTokens: cacheReadTokens,
      cacheWriteTokens: cacheWriteTokens,
    );

    add('input_tokens', inputTokens);
    add('output_tokens', outputTokens);
    add('cache_read_tokens', cacheReadTokens);
    add('cache_write_tokens', cacheWriteTokens);
    add('total_tokens', inputTokens + outputTokens);
    add('effective_tokens', effectiveDelta);
    final accumulatedCostUsd = (costData['estimated_cost_usd'] as num?)?.toDouble();
    costData['estimated_cost_usd'] = reportedCostUsd == null
        ? accumulatedCostUsd
        : (accumulatedCostUsd ?? 0) + reportedCostUsd;
    add('cost_reported_turn_count', reportedCostUsd == null ? 0 : 1);
    add('turn_count', 1);
    costData['provider'] = existingProvider ?? provider;
    costData['token_usage_complete'] =
        (before == null || before.isEmpty || before['token_usage_complete'] == true) &&
        (before?['pending_accounting_turn_id'] == null ||
            before?['pending_accounting_turn_id'] == turnId ||
            evidence) &&
        result.tokenUsageComplete;
    costData['last_accounted_turn_id'] = turnId;
    // Late and isolated readings add spend without replacing a newer native-session baseline.
    if (!evidence && (kv.backend == null || before?['pending_accounting_turn_id'] == turnId)) {
      costData.remove('pending_accounting_turn_id');
      if (result.claudeUsageSnapshot case final snapshot?) {
        costData['claude_native_snapshot'] = snapshot.toJson();
      } else if (provider == 'claude') {
        costData.remove('claude_native_snapshot');
      }
    }
    await kv.set(key, jsonEncode(costData));
  }

  /// Waits for queued turn records before shutdown closes the KV store.
  Future<void> drain() => withUsageLock(() => Future<void>.value());

  /// Hosted callers supply the admitted turn ID and normalized provider reading.
  /// Standalone callers log a failed write, so accounting never fails their turn.
  Future<void> record(
    UsageEvent event, {
    String? attemptId,
    TurnResult? result,
    bool estimated = false,
    bool reportsCost = true,
  }) {
    if (hosted) {
      if (attemptId == null || result == null) {
        throw ArgumentError('Hosted usage requires an admitted attempt and reading');
      }
      return _settle(attemptId, event, result, estimated, reportsCost);
    }
    return withUsageLock(() async {
      try {
        await _updateDailyAggregate(event);
      } catch (e) {
        _log.warning('Failed to update daily aggregate: $e');
      }
    });
  }

  /// Returns today's daily usage aggregate from KV, or null if unavailable.
  Future<Map<String, dynamic>?> dailySummary() => dailySummaryForDate(dailyKeyFor(DateTime.now()));

  /// Returns the daily usage aggregate for the given [dateKey].
  ///
  /// The [dateKey] format matches [dailyKeyFor] output: `usage_daily:YYYY-MM-DD`.
  /// Returns null if no data exists for that date or KV is unavailable.
  Future<Map<String, dynamic>?> dailySummaryForDate(String dateKey) async {
    if (!hosted) return withUsageLock(() => _read(dateKey));
    final summary = await _read(dateKey);
    if (summary == null) {
      if ((await _kv!.backend!.query('SELECT 1 FROM usage_events WHERE day_key=? LIMIT 1', [dateKey])).isEmpty) {
        return null;
      }
    } else if (summary['total_input_tokens'] is int && summary['total_output_tokens'] is int) {
      return summary;
    }
    throw StateError('Daily usage unavailable');
  }

  Future<Map<String, dynamic>?> _read(String dateKey) async {
    final kv = _kv;
    if (kv == null) return null;
    final raw = await kv.get(dateKey);
    if (raw == null) return null;
    return jsonDecode(raw) as Map<String, dynamic>;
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

    _addReading(aggregate, event, event.agentName);
    await kv.set(key, jsonEncode(aggregate));
  }

  static void _addReading(Map<String, dynamic> aggregate, UsageEvent event, String agent) {
    aggregate['total_input_tokens'] = (aggregate['total_input_tokens'] as int) + event.inputTokens;
    aggregate['total_output_tokens'] = (aggregate['total_output_tokens'] as int) + event.outputTokens;
    aggregate['token_usage_complete'] = aggregate['token_usage_complete'] == true && event.tokenUsageComplete;

    final byAgent = aggregate['by_agent'] as Map<String, dynamic>;
    final agentData = byAgent[agent] as Map<String, dynamic>? ?? {'input': 0, 'output': 0, 'turns': 0};

    agentData['input'] = (agentData['input'] as int) + event.inputTokens;
    agentData['output'] = (agentData['output'] as int) + event.outputTokens;
    agentData['turns'] = (agentData['turns'] as int) + 1;
    byAgent[agent] = agentData;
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
