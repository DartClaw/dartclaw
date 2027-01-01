/// Where one prompt-job fire stands.
enum PromptJobRunStatus {
  /// The fire has a prompt and its attempts have not ended, or the server stopped before they did.
  running,

  /// The fire's last attempt produced its result. Delivery settles separately.
  completed,

  /// Every attempt failed, or the fire was cut off by a server stop.
  failed;

  /// The status stored as [name], or `null` when no status has that name.
  static PromptJobRunStatus? tryParse(String name) => values.asNameMap()[name];
}

/// Content-free outcome and metrics for an audited built-in fire.
enum PromptJobOutcome { empty, noFindings, reviewed, deferred, refused, interrupted }

final class PromptJobRunDetails(
  final PromptJobOutcome outcome, {
  required final int calls,
  required final int reviewed,
  required final int proposals,
  final int earlier = 0,
  final int? deferred,
  final int? inputTokens,
  final int? outputTokens,
  final int cacheReadTokens = 0,
  final int cacheWriteTokens = 0,
  final double? costUsd,
}) {
  Map<String, Object?> toJson() => {
    'outcome': outcome.name,
    'calls': calls,
    'reviewed': reviewed,
    'proposals': proposals,
    'earlier': earlier,
    'deferred': ?deferred,
    'input_tokens': ?inputTokens,
    'output_tokens': ?outputTokens,
    'cache_read_tokens': cacheReadTokens,
    'cache_write_tokens': cacheWriteTokens,
    'cost_usd': ?costUsd,
  };

  factory fromJson(Map<String, Object?> json) => PromptJobRunDetails(
    PromptJobOutcome.values.byName(json['outcome'] as String),
    calls: json['calls'] as int,
    reviewed: json['reviewed'] as int,
    proposals: json['proposals'] as int,
    earlier: json['earlier'] as int? ?? 0,
    deferred: json['deferred'] as int?,
    inputTokens: json['input_tokens'] as int?,
    outputTokens: json['output_tokens'] as int?,
    cacheReadTokens: json['cache_read_tokens'] as int? ?? 0,
    cacheWriteTokens: json['cache_write_tokens'] as int? ?? 0,
    costUsd: (json['cost_usd'] as num?)?.toDouble(),
  );
}

/// The durable record of one admitted scheduled fire, including retries.
/// [sessionId] and [error] belong to the last attempt. Tokens sum executed attempts.
/// A running record has no [endedAt]. A server stop can mark it failed without an end time.
final class PromptJobRun({
  required final String id,
  required final String jobId,
  required DateTime startedAt,
  DateTime? endedAt,
  required final PromptJobRunStatus status,
  final String? sessionId,
  final String? error,
  final int inputTokens = 0,
  final int outputTokens = 0,
  final int cacheReadTokens = 0,
  final int cacheWriteTokens = 0,
  final PromptJobRunDetails? details,

  /// Whether the fire's receipt says nobody received the result. Only a listing reads it.
  final bool undelivered = false,
}) {
  final DateTime startedAt = startedAt.toUtc();
  final DateTime? endedAt = endedAt?.toUtc();
}

/// Filters a prompt-job run listing; every set field must match, and both time bounds are inclusive.
final class const PromptJobRunFilter({
  final String? jobId,
  final PromptJobRunStatus? status,
  final DateTime? since,
  final DateTime? until,
});
