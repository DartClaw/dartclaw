/// Where one prompt-job fire stands.
enum PromptJobRunStatus {
  /// The fire has a prompt and its attempts have not ended, or the server stopped before they did.
  running,

  /// The fire's last attempt delivered its result.
  completed,

  /// Every attempt failed, or the fire was cut off by a server stop.
  failed;

  /// The status stored as [name], or `null` when no status has that name.
  static PromptJobRunStatus? tryParse(String name) => values.asNameMap()[name];
}

/// The durable record of one fire of a scheduled prompt job, retries included.
///
/// A record exists only for a fire that had a prompt to run. [sessionId] and [error] are the last attempt's; the
/// token totals sum every attempt's turn outcome and stay 0 while [status] is [PromptJobRunStatus.running]. A record
/// marked failed because the server stopped mid-fire has no [endedAt].
final class PromptJobRun {
  /// Creates a record; [startedAt] and [endedAt] are kept in UTC.
  new({
    required this.id,
    required this.jobId,
    required DateTime startedAt,
    DateTime? endedAt,
    required this.status,
    this.sessionId,
    this.error,
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.cacheReadTokens = 0,
    this.cacheWriteTokens = 0,
  }) : startedAt = startedAt.toUtc(),
       endedAt = endedAt?.toUtc();

  final String id;

  /// The scheduled job's id, as `scheduling.jobs` names it.
  final String jobId;

  /// When the fire had its prompt.
  final DateTime startedAt;

  /// When the fire's attempts ended; `null` while running or when the server stopped first.
  final DateTime? endedAt;

  final PromptJobRunStatus status;

  /// The cron session of the last attempt, when one was opened.
  final String? sessionId;

  /// The last attempt's error, or why the fire was cut off.
  final String? error;

  final int inputTokens;
  final int outputTokens;
  final int cacheReadTokens;
  final int cacheWriteTokens;
}

/// Filters a prompt-job run listing; every set field must match, and [since] and [until] are inclusive.
final class PromptJobRunFilter {
  /// Creates a filter; an unset field matches every record.
  const new({this.jobId, this.status, this.since, this.until});

  /// Records of this job.
  final String? jobId;

  /// Records with this status.
  final PromptJobRunStatus? status;

  /// Records started at or after this time.
  final DateTime? since;

  /// Records started at or before this time.
  final DateTime? until;
}
