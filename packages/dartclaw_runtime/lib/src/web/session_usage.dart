import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';

/// A session's `session_cost:` entry. [reportedCostUsd] sums the [costReportedTurnCount] of [turnCount] turns that
/// reported a cost.
typedef SessionUsageRecord = ({
  int? inputTokens,
  int? outputTokens,
  int? cachedInputTokens,
  int? effectiveTokens,
  double? reportedCostUsd,
  int turnCount,
  int costReportedTurnCount,
  String provider,
});

SessionUsageRecord emptyUsage(String provider) => (
  inputTokens: null,
  outputTokens: null,
  cachedInputTokens: null,
  effectiveTokens: null,
  reportedCostUsd: null,
  turnCount: 0,
  costReportedTurnCount: 0,
  provider: provider,
);

Future<SessionUsageRecord> readSessionUsage(
  KvService? kvService,
  String sessionId, {
  String defaultProvider = 'claude',
}) async {
  if (kvService == null) return emptyUsage(defaultProvider);
  return _decode(await kvService.get('session_cost:$sessionId'), defaultProvider);
}

/// Reads the usage of every session in [sessionIds] at once; one without an entry is [emptyUsage].
Future<Map<String, SessionUsageRecord>> readSessionUsages(KvService kvService, Set<String> sessionIds) async {
  final stored = await kvService.getAll(sessionIds.map((id) => 'session_cost:$id'));
  return {for (final id in sessionIds) id: _decode(stored['session_cost:$id'], 'claude')};
}

SessionUsageRecord _decode(String? raw, String defaultProvider) {
  if (raw == null) return emptyUsage(defaultProvider);

  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) return emptyUsage(defaultProvider);

    return (
      inputTokens: (decoded['input_tokens'] as num?)?.toInt(),
      outputTokens: (decoded['output_tokens'] as num?)?.toInt(),
      cachedInputTokens: (decoded['cache_read_tokens'] as num?)?.toInt(),
      effectiveTokens: (decoded['effective_tokens'] as num?)?.toInt(),
      reportedCostUsd: (decoded['estimated_cost_usd'] as num?)?.toDouble(),
      turnCount: (decoded['turn_count'] as num?)?.toInt() ?? 0,
      costReportedTurnCount: (decoded['cost_reported_turn_count'] as num?)?.toInt() ?? 0,
      provider: switch (decoded['provider']) {
        final String value when value.trim().isNotEmpty => value,
        _ => defaultProvider,
      },
    );
  } catch (e) {
    return emptyUsage(defaultProvider);
  }
}
