import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';

/// A session's `session_cost:` entry: [estimatedCostUsd] only when every turn reported cost, and [reportedCostUsd]
/// the sum over the [costReportedTurnCount] of [turnCount] turns that did.
typedef SessionUsageRecord = ({
  int? inputTokens,
  int? outputTokens,
  int? cachedInputTokens,
  int? effectiveTokens,
  double? estimatedCostUsd,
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
  estimatedCostUsd: null,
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

  final raw = await kvService.get('session_cost:$sessionId');
  if (raw == null) return emptyUsage(defaultProvider);

  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) return emptyUsage(defaultProvider);

    // Prefer canonical field names (written by TurnRunner);
    // fall back to legacy 'cached_input_tokens' for KV entries written
    // by older versions.
    final cacheReadTokens =
        (decoded['cache_read_tokens'] as num?)?.toInt() ?? (decoded['cached_input_tokens'] as num?)?.toInt();
    final turnCount = (decoded['turn_count'] as num?)?.toInt() ?? 0;
    final costReportedTurnCount = (decoded['cost_reported_turn_count'] as num?)?.toInt() ?? 0;
    final reportedCostUsd = (decoded['estimated_cost_usd'] as num?)?.toDouble();
    final hasCompleteCost = turnCount > 0 && costReportedTurnCount == turnCount;
    return (
      inputTokens: (decoded['input_tokens'] as num?)?.toInt(),
      outputTokens: (decoded['output_tokens'] as num?)?.toInt(),
      cachedInputTokens: cacheReadTokens,
      effectiveTokens: (decoded['effective_tokens'] as num?)?.toInt(),
      estimatedCostUsd: hasCompleteCost ? reportedCostUsd : null,
      reportedCostUsd: reportedCostUsd,
      turnCount: turnCount,
      costReportedTurnCount: costReportedTurnCount,
      provider: switch (decoded['provider']) {
        final String value when value.trim().isNotEmpty => value,
        _ => defaultProvider,
      },
    );
  } catch (e) {
    return emptyUsage(defaultProvider);
  }
}
