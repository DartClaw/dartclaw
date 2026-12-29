import 'dart:convert';

/// The skill the engine runs to resolve a promotion conflict.
const mergeResolveSkill = 'dartclaw:merge-resolve';

/// The step id of one merge-resolve attempt for an iteration of the foreach
/// step [foreachStepId], which `stepDefaults` patterns match.
String mergeResolveStepId(String foreachStepId, {required int iteration, required int attempt}) =>
    '_merge_resolve_${foreachStepId}_${iteration}_$attempt';

/// Declared output key carrying the merge-resolve skill's terminal outcome.
const mergeResolveOutcomeKey = 'merge_resolve.outcome';

/// Declared output key carrying the merge-resolve skill's error or
/// cancellation message.
const mergeResolveErrorMessageKey = 'merge_resolve.error_message';

/// Closed vocabulary for [mergeResolveOutcomeKey].
///
/// The single authority for the outcome contract: the step declares it as the
/// output's `enum` schema, and the coordinator validates the returned value
/// against it once. A value outside this set fails the attempt (ADR-054).
const mergeResolveOutcomeValues = <String>['resolved', 'failed', 'cancelled'];

/// Structured artifact produced for each merge-resolution attempt (Decision 9, 11 fields).
///
/// Persisted as JSON via `TaskRepository.insertArtifact` with
/// `name: merge_resolve_iter_<iterIndex>_attempt_<n>.json` and `kind: ArtifactKind.data`.
final class MergeResolveAttemptArtifact {
  final int iterationIndex;
  final String storyId;
  final int attemptNumber;
  final String outcome;
  final List<String> conflictedFiles;
  final String resolutionSummary;
  final String? errorMessage;
  final String agentSessionId;
  final int tokensUsed;
  final DateTime? startedAt;
  final int? elapsedMs;

  const new({
    required this.iterationIndex,
    required this.storyId,
    required this.attemptNumber,
    required this.outcome,
    required this.conflictedFiles,
    required this.resolutionSummary,
    this.errorMessage,
    required this.agentSessionId,
    required this.tokensUsed,
    this.startedAt,
    this.elapsedMs,
  });

  Map<String, dynamic> toJson() => {
    'iteration_index': iterationIndex,
    'story_id': storyId,
    'attempt_number': attemptNumber,
    'outcome': outcome,
    'conflicted_files': conflictedFiles,
    'resolution_summary': resolutionSummary,
    'error_message': errorMessage,
    'agent_session_id': agentSessionId,
    'tokens_used': tokensUsed,
    if (startedAt != null) 'started_at': startedAt!.toIso8601String(),
    if (elapsedMs != null) 'elapsed_ms': elapsedMs,
  };

  String toJsonString() => jsonEncode(toJson());

  factory fromJson(Map<String, dynamic> json) => MergeResolveAttemptArtifact(
    iterationIndex: json['iteration_index'] as int,
    storyId: json['story_id'] as String? ?? '',
    attemptNumber: json['attempt_number'] as int,
    outcome: json['outcome'] as String,
    conflictedFiles: (json['conflicted_files'] as List?)?.cast<String>() ?? const [],
    resolutionSummary: json['resolution_summary'] as String? ?? '',
    errorMessage: json['error_message'] as String?,
    agentSessionId: json['agent_session_id'] as String? ?? '',
    tokensUsed: json['tokens_used'] as int? ?? 0,
    startedAt: json['started_at'] != null ? DateTime.tryParse(json['started_at'] as String) : null,
    elapsedMs: json['elapsed_ms'] as int?,
  );

  MergeResolveAttemptArtifact copyWith({
    String? outcome,
    String? errorMessage,
    bool clearErrorMessage = false,
    int? elapsedMs,
  }) => MergeResolveAttemptArtifact(
    iterationIndex: iterationIndex,
    storyId: storyId,
    attemptNumber: attemptNumber,
    outcome: outcome ?? this.outcome,
    conflictedFiles: conflictedFiles,
    resolutionSummary: resolutionSummary,
    errorMessage: clearErrorMessage ? null : (errorMessage ?? this.errorMessage),
    agentSessionId: agentSessionId,
    tokensUsed: tokensUsed,
    startedAt: startedAt,
    elapsedMs: elapsedMs ?? this.elapsedMs,
  );
}
