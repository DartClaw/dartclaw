part of 'dartclaw_event.dart';

/// Intermediate sealed type for workflow lifecycle events.
sealed class WorkflowLifecycleEvent extends DartclawEvent {
  /// Identifier of the workflow run associated with the event.
  String get runId;

  @override
  DateTime get timestamp;

  Map<String, dynamic> toJson();

  static WorkflowLifecycleEvent fromJson(Map<String, dynamic> json) {
    final type = _requiredString(json, 'type');
    return switch (type) {
      'workflow_status_changed' => WorkflowRunStatusChangedEvent.fromJson(json),
      'workflow_step_completed' => WorkflowStepCompletedEvent.fromJson(json),
      'parallel_group_completed' => ParallelGroupCompletedEvent.fromJson(json),
      'workflow_budget_warning' => WorkflowBudgetWarningEvent.fromJson(json),
      'loop_iteration_completed' => LoopIterationCompletedEvent.fromJson(json),
      'map_iteration_completed' => MapIterationCompletedEvent.fromJson(json),
      'approval_requested' || 'workflow_approval_requested' => WorkflowApprovalRequestedEvent.fromJson(json),
      'approval_resolved' || 'workflow_approval_resolved' => WorkflowApprovalResolvedEvent.fromJson(json),
      'map_step_completed' => MapStepCompletedEvent.fromJson(json),
      'workflow_serialization_enacted' => WorkflowSerializationEnactedEvent.fromJson(json),
      'step_skipped' => StepSkippedEvent.fromJson(json),
      _ => throw FormatException('Unknown workflow lifecycle event type "$type"'),
    };
  }
}

/// Fired when a workflow run changes status.
// NOT_ALERTABLE: workflow lifecycle telemetry — surfaced via SSE only
final class WorkflowRunStatusChangedEvent({
  @override required final String runId,

  /// Name of the workflow definition being executed.
  required final String definitionName,

  /// Previous status before the transition.
  required final WorkflowRunStatus oldStatus,

  /// New status after the transition.
  required final WorkflowRunStatus newStatus,

  /// Error message when transitioning to paused or failed.
  final String? errorMessage,

  @override required final DateTime timestamp,
}) extends WorkflowLifecycleEvent {
  factory fromJson(Map<String, dynamic> json) => WorkflowRunStatusChangedEvent(
    runId: _requiredString(json, 'runId'),
    definitionName: _optionalString(json, 'definitionName') ?? '',
    oldStatus: _workflowRunStatus(json, 'oldStatus'),
    newStatus: _workflowRunStatus(json, 'newStatus'),
    errorMessage: _optionalString(json, 'errorMessage'),
    timestamp: _timestampFromJson(json),
  );

  @override
  Map<String, dynamic> toJson() => _workflowEventJson({
    'type': 'workflow_status_changed',
    'runId': runId,
    'oldStatus': oldStatus.name,
    'newStatus': newStatus.name,
    'errorMessage': errorMessage,
  });

  @override
  String toString() =>
      'WorkflowRunStatusChangedEvent(run: $runId, ${oldStatus.name} -> ${newStatus.name}'
      '${errorMessage != null ? ', error: $errorMessage' : ''})';
}

/// Fired when a workflow step completes (success or failure).
// NOT_ALERTABLE: workflow lifecycle telemetry — surfaced via SSE only
final class WorkflowStepCompletedEvent({
  @override required final String runId,

  /// Identifier of the completed step.
  required final String stepId,

  /// Human-readable step name.
  required final String stepName,

  /// 0-based index of the step in the definition.
  required final int stepIndex,

  /// Total number of steps in the definition.
  required final int totalSteps,

  /// Identifier of the child task that executed the step.
  required final String taskId,

  /// Optional short label that scopes repeated step executions.
  final String? displayScope,

  /// Whether the step completed successfully.
  required final bool success,

  /// Semantic outcome the executor recorded for the step (`succeeded`,
  /// `failed`, `cancelled`, `needsInput`/`blocked`, `skipped`), or null when the
  /// emit site has no per-step outcome.
  final String? outcome,

  /// Human-readable reason the step settled with this [outcome], or null when
  /// none was recorded. For a failed or blocked step this is the operator-facing
  /// explanation surfaced inline in the console.
  final String? reason,

  /// Tokens consumed by this step, or null when accounting is unavailable.
  required final int? tokenCount,

  @override required final DateTime timestamp,
}) extends WorkflowLifecycleEvent {
  factory fromJson(Map<String, dynamic> json) {
    final stepId = _requiredString(json, 'stepId');
    return WorkflowStepCompletedEvent(
      runId: _requiredString(json, 'runId'),
      stepId: stepId,
      stepName: _optionalString(json, 'stepName') ?? stepId,
      stepIndex: _requiredInt(json, 'stepIndex'),
      totalSteps: _requiredInt(json, 'totalSteps'),
      taskId: _requiredString(json, 'taskId'),
      displayScope: _optionalString(json, 'displayScope'),
      success: _requiredBool(json, 'success'),
      outcome: _optionalString(json, 'outcome'),
      reason: _optionalString(json, 'reason'),
      tokenCount: _optionalInt(json, 'tokenCount'),
      timestamp: _timestampFromJson(json),
    );
  }

  /// [stepName] is deliberately not transported (the wire shape predates it);
  /// [WorkflowStepCompletedEvent.fromJson] falls back to [stepId], so
  /// round-trips are JSON-equal but not object-equal when the two differ.
  @override
  Map<String, dynamic> toJson() => _workflowEventJson({
    'type': 'workflow_step_completed',
    'runId': runId,
    'stepId': stepId,
    'stepIndex': stepIndex,
    'totalSteps': totalSteps,
    'taskId': taskId,
    'displayScope': displayScope,
    'success': success,
    'outcome': outcome,
    'reason': reason,
    'tokenCount': tokenCount,
  });

  @override
  String toString() =>
      'WorkflowStepCompletedEvent(run: $runId, step: $stepId [$stepIndex/$totalSteps], '
      'task: $taskId${displayScope != null ? ', scope: $displayScope' : ''}, '
      'success: $success${outcome != null ? ', outcome: $outcome' : ''}, tokens: $tokenCount)';
}

/// Fired when a workflow-owned harness worker finishes a turn.
// NOT_ALERTABLE: workflow progress telemetry — surfaced via SSE only
final class WorkflowCliTurnProgressEvent({
  /// Task whose workflow-owned CLI invocation emitted the progress signal.
  required final String taskId,

  /// DartClaw session that owns the workflow task.
  required final String sessionId,

  /// Provider ID (`codex`, `claude`, ...).
  required final String provider,

  /// 1-based turn index within the workflow prompt chain.
  required final int turnIndex,

  /// Additive known tokens accumulated by this workflow step.
  required final int cumulativeTokens,

  /// Known input tokens accumulated by this workflow step.
  required final int inputTokens,

  /// Known output tokens accumulated by this workflow step.
  required final int outputTokens,

  /// Known cache-read tokens accumulated by this workflow step.
  required final int cacheReadTokens,

  /// Known cache-write tokens accumulated by this workflow step.
  required final int cacheWriteTokens,

  /// Whether every turn included in these counters was fully measured.
  final bool tokenUsageComplete = false,

  @override required final DateTime timestamp,
}) extends DartclawEvent {
  @override
  String toString() =>
      'WorkflowCliTurnProgressEvent(task: $taskId, provider: $provider, '
      'turn: $turnIndex, cumulative: $cumulativeTokens)';
}

final class WorkflowCliStallEvent({
  required final String provider,
  required final String stepName,
  required final Duration silentDuration,
  required final String action,

  @override required final DateTime timestamp,
}) extends DartclawEvent {
  @override
  String toString() =>
      'WorkflowCliStallEvent(provider: $provider, step: $stepName, silentDuration: $silentDuration, action: $action)';
}

/// Fired when all steps in a parallel group complete (success or partial failure).
// NOT_ALERTABLE: workflow lifecycle telemetry — surfaced via SSE only
final class ParallelGroupCompletedEvent({
  @override required final String runId,

  /// Step IDs in the parallel group, in definition order.
  required final List<String> stepIds,

  /// Number of steps that completed successfully.
  required final int successCount,

  /// Number of steps that failed.
  required final int failureCount,

  /// Total tokens consumed by all steps in the group.
  required final int totalTokens,

  @override required final DateTime timestamp,
}) extends WorkflowLifecycleEvent {
  factory fromJson(Map<String, dynamic> json) => ParallelGroupCompletedEvent(
    runId: _requiredString(json, 'runId'),
    stepIds: _requiredStringList(json, 'stepIds'),
    successCount: _requiredInt(json, 'successCount'),
    failureCount: _requiredInt(json, 'failureCount'),
    totalTokens: _requiredInt(json, 'totalTokens'),
    timestamp: _timestampFromJson(json),
  );

  @override
  Map<String, dynamic> toJson() => _workflowEventJson({
    'type': 'parallel_group_completed',
    'runId': runId,
    'stepIds': stepIds,
    'successCount': successCount,
    'failureCount': failureCount,
    'totalTokens': totalTokens,
  });

  @override
  String toString() =>
      'ParallelGroupCompletedEvent(run: $runId, steps: ${stepIds.length}, '
      'success: $successCount, failed: $failureCount)';
}

/// Fired when a workflow run's cumulative token consumption reaches the warning threshold.
final class WorkflowBudgetWarningEvent({
  @override required final String runId,

  /// Name of the workflow definition.
  required final String definitionName,

  /// Fraction of token budget consumed (0.0–1.0+).
  required final double consumedPercent,

  /// Actual tokens consumed at time of warning.
  required final int consumed,

  /// Token budget limit that is being approached.
  required final int limit,

  @override required final DateTime timestamp,
}) extends WorkflowLifecycleEvent {
  factory fromJson(Map<String, dynamic> json) => WorkflowBudgetWarningEvent(
    runId: _requiredString(json, 'runId'),
    definitionName: _requiredString(json, 'definitionName'),
    consumedPercent: _requiredDouble(json, 'consumedPercent'),
    consumed: _requiredInt(json, 'consumed'),
    limit: _requiredInt(json, 'limit'),
    timestamp: _timestampFromJson(json),
  );

  @override
  Map<String, dynamic> toJson() => _workflowEventJson({
    'type': 'workflow_budget_warning',
    'runId': runId,
    'definitionName': definitionName,
    'consumedPercent': consumedPercent,
    'consumed': consumed,
    'limit': limit,
    'timestamp': timestamp.toIso8601String(),
  });

  @override
  String toString() =>
      'WorkflowBudgetWarningEvent(run: $runId, '
      '${(consumedPercent * 100).toStringAsFixed(0)}% consumed: $consumed/$limit tokens)';
}

/// Fired after each loop iteration completes (whether or not the exit gate passed).
// NOT_ALERTABLE: workflow loop telemetry — surfaced via SSE only
final class LoopIterationCompletedEvent({
  @override required final String runId,

  /// ID of the loop definition.
  required final String loopId,

  /// Completed iteration number (1-based).
  required final int iteration,

  /// Maximum iterations configured for this loop.
  required final int maxIterations,

  /// Whether the exit gate passed on this iteration.
  required final bool gateResult,

  @override required final DateTime timestamp,
}) extends WorkflowLifecycleEvent {
  factory fromJson(Map<String, dynamic> json) => LoopIterationCompletedEvent(
    runId: _requiredString(json, 'runId'),
    loopId: _requiredString(json, 'loopId'),
    iteration: _requiredInt(json, 'iteration'),
    maxIterations: _requiredInt(json, 'maxIterations'),
    gateResult: _requiredBool(json, 'gateResult'),
    timestamp: _timestampFromJson(json),
  );

  @override
  Map<String, dynamic> toJson() => _workflowEventJson({
    'type': 'loop_iteration_completed',
    'runId': runId,
    'loopId': loopId,
    'iteration': iteration,
    'maxIterations': maxIterations,
    'gateResult': gateResult,
  });

  @override
  String toString() =>
      'LoopIterationCompletedEvent(run: $runId, loop: $loopId, '
      'iteration: $iteration/$maxIterations, gate: $gateResult)';
}

/// Fired when a single iteration of a map/fan-out step completes.
// NOT_ALERTABLE: progress telemetry — surfaced via SSE only
final class MapIterationCompletedEvent({
  @override required final String runId,

  /// Identifier of the map step.
  required final String stepId,

  /// 0-based index of this iteration in the collection.
  required final int iterationIndex,

  /// Total number of items in the collection.
  required final int totalIterations,

  /// Item's `id` field if present (e.g. "s01"). Null if items have no `id`.
  final String? itemId,

  /// Task that executed this iteration.
  required final String taskId,

  /// Whether the iteration completed successfully.
  required final bool success,

  /// Semantic outcome the executor recorded for the iteration's child step
  /// (`succeeded`, `failed`, `needsInput`/`blocked`), or null for aggregate/
  /// cancelled events with no per-child outcome.
  final String? outcome,

  /// Human-readable reason the iteration settled with this [outcome], or null
  /// when none was recorded. Surfaced inline for failed/blocked iterations.
  final String? reason,

  /// Tokens consumed by this iteration, or null when accounting is unavailable.
  required final int? tokenCount,

  @override required final DateTime timestamp,
}) extends WorkflowLifecycleEvent {
  factory fromJson(Map<String, dynamic> json) => MapIterationCompletedEvent(
    runId: _requiredString(json, 'runId'),
    stepId: _requiredString(json, 'stepId'),
    iterationIndex: _requiredInt(json, 'iterationIndex'),
    totalIterations: _requiredInt(json, 'totalIterations'),
    itemId: _optionalString(json, 'itemId'),
    taskId: _requiredString(json, 'taskId'),
    success: _requiredBool(json, 'success'),
    outcome: _optionalString(json, 'outcome'),
    reason: _optionalString(json, 'reason'),
    tokenCount: _optionalInt(json, 'tokenCount'),
    timestamp: _timestampFromJson(json),
  );

  @override
  Map<String, dynamic> toJson() => _workflowEventJson({
    'type': 'map_iteration_completed',
    'runId': runId,
    'stepId': stepId,
    'iterationIndex': iterationIndex,
    'totalIterations': totalIterations,
    'itemId': itemId,
    'displayScope': itemId,
    'taskId': taskId,
    'success': success,
    'outcome': outcome,
    'reason': reason,
    'tokenCount': tokenCount,
  });

  @override
  String toString() =>
      'MapIterationCompletedEvent(run: $runId, step: $stepId, '
      'iter: $iterationIndex/$totalIterations, task: $taskId, success: $success'
      '${outcome != null ? ', outcome: $outcome' : ''})';
}

/// Fired when a workflow approval step requests a decision.
// NOT_ALERTABLE: workflow approval telemetry — surfaced via SSE only
final class WorkflowApprovalRequestedEvent({
  @override required final String runId,

  /// Identifier of the approval step.
  required final String stepId,

  /// Resolved approval message (the step's prompt).
  required final String message,

  /// Optional timeout in seconds before the approval auto-cancels.
  final int? timeoutSeconds,

  @override required final DateTime timestamp,
}) extends WorkflowLifecycleEvent {
  factory fromJson(Map<String, dynamic> json) => WorkflowApprovalRequestedEvent(
    runId: _requiredString(json, 'runId'),
    stepId: _requiredString(json, 'stepId'),
    message: _requiredString(json, 'message'),
    timeoutSeconds: _optionalInt(json, 'timeoutSeconds'),
    timestamp: _timestampFromJson(json),
  );

  @override
  Map<String, dynamic> toJson() => _workflowEventJson({
    'type': 'approval_requested',
    'runId': runId,
    'stepId': stepId,
    'message': message,
    'timeoutSeconds': timeoutSeconds,
    'timestamp': timestamp.toIso8601String(),
  });

  @override
  String toString() =>
      'WorkflowApprovalRequestedEvent(run: $runId, step: $stepId'
      '${timeoutSeconds != null ? ', timeout: ${timeoutSeconds}s' : ''})';
}

/// Fired when an approval step is resolved (approved or rejected).
// NOT_ALERTABLE: workflow approval telemetry — surfaced via SSE only
final class WorkflowApprovalResolvedEvent({
  @override required final String runId,

  /// Identifier of the approval step that was resolved.
  required final String stepId,

  /// Whether the approval was accepted (true) or rejected (false). Always
  /// false when [changesRequested].
  required final bool approved,

  /// Optional rejection feedback from the operator.
  final String? feedback,

  /// Whether the gate was sent back to its revise step rather than approved or rejected.
  final bool changesRequested = false,

  /// The request-changes round this resolution started, when [changesRequested].
  final int? revision,

  /// The gate's bound on request-changes rounds, when [changesRequested].
  final int? maxRevisions,

  @override required final DateTime timestamp,
}) extends WorkflowLifecycleEvent {
  factory fromJson(Map<String, dynamic> json) => WorkflowApprovalResolvedEvent(
    runId: _requiredString(json, 'runId'),
    stepId: _requiredString(json, 'stepId'),
    approved: _requiredBool(json, 'approved'),
    feedback: _optionalString(json, 'feedback'),
    changesRequested: json['changesRequested'] == true,
    revision: _optionalInt(json, 'revision'),
    maxRevisions: _optionalInt(json, 'maxRevisions'),
    timestamp: _timestampFromJson(json),
  );

  @override
  Map<String, dynamic> toJson() => _workflowEventJson({
    'type': 'approval_resolved',
    'runId': runId,
    'stepId': stepId,
    'approved': approved,
    'feedback': feedback,
    'changesRequested': changesRequested ? true : null,
    'revision': revision,
    'maxRevisions': maxRevisions,
    'timestamp': timestamp.toIso8601String(),
  });

  @override
  String toString() =>
      'WorkflowApprovalResolvedEvent(run: $runId, step: $stepId, '
      '${changesRequested ? 'changesRequested: $revision/$maxRevisions' : 'approved: $approved'}'
      '${feedback != null ? ', feedback: $feedback' : ''})';
}

/// Fired when all iterations of a map/fan-out step have settled.
// NOT_ALERTABLE: progress telemetry — surfaced via SSE only
final class MapStepCompletedEvent({
  @override required final String runId,

  /// Identifier of the map step.
  required final String stepId,

  /// Human-readable name of the step.
  required final String stepName,

  /// Total number of items in the collection.
  required final int totalIterations,

  /// Number of iterations that completed successfully.
  required final int successCount,

  /// Number of iterations that failed.
  required final int failureCount,

  /// Number of iterations that were cancelled (e.g. due to budget exhaustion).
  required final int cancelledCount,

  /// Number of iterations that settled blocked (`needsInput`, recoverable),
  /// distinct from a hard failure. Defaults to 0 for callers that do not track
  /// blocked items.
  final int blockedCount = 0,

  /// Aggregate tokens consumed across all completed iterations.
  required final int totalTokens,

  @override required final DateTime timestamp,
}) extends WorkflowLifecycleEvent {
  factory fromJson(Map<String, dynamic> json) => MapStepCompletedEvent(
    runId: _requiredString(json, 'runId'),
    stepId: _requiredString(json, 'stepId'),
    stepName: _requiredString(json, 'stepName'),
    totalIterations: _requiredInt(json, 'totalIterations'),
    successCount: _requiredInt(json, 'successCount'),
    failureCount: _requiredInt(json, 'failureCount'),
    cancelledCount: _requiredInt(json, 'cancelledCount'),
    blockedCount: _optionalInt(json, 'blockedCount') ?? 0,
    totalTokens: _requiredInt(json, 'totalTokens'),
    timestamp: _timestampFromJson(json),
  );

  @override
  Map<String, dynamic> toJson() => _workflowEventJson({
    'type': 'map_step_completed',
    'runId': runId,
    'stepId': stepId,
    'stepName': stepName,
    'totalIterations': totalIterations,
    'successCount': successCount,
    'failureCount': failureCount,
    'cancelledCount': cancelledCount,
    'blockedCount': blockedCount,
    'totalTokens': totalTokens,
  });

  @override
  String toString() =>
      'MapStepCompletedEvent(run: $runId, step: $stepId, '
      'total: $totalIterations, ok: $successCount, fail: $failureCount, '
      'blocked: $blockedCount, cancelled: $cancelledCount, tokens: $totalTokens)';
}

/// Fired once per workflow run when a merge-conflict escalation first triggers
/// serialize-remaining mode for any foreach step — parallel execution of that
/// step is halted and remaining iterations will run serially.
///
/// Exactly one event is emitted per run: if multiple foreach
/// steps in the same run each escalate, only the first emits this event;
/// subsequent steps still enter serial mode but do not re-emit. The
/// [foreachStepId] field identifies the step that triggered the run-level
/// transition.
// NOT_ALERTABLE: workflow governance telemetry — surfaced via SSE only
final class WorkflowSerializationEnactedEvent({
  @override required final String runId,

  /// Identifier of the foreach step that entered serial mode.
  required final String foreachStepId,

  /// Zero-based index of the iteration whose merge conflict triggered escalation.
  required final int failingIterationIndex,

  /// Attempt number (1-based) of the failing merge attempt.
  required final int failedAttemptNumber,

  @override required final DateTime timestamp,
}) extends WorkflowLifecycleEvent {
  factory fromJson(Map<String, dynamic> json) => WorkflowSerializationEnactedEvent(
    runId: _requiredString(json, 'runId'),
    foreachStepId: _requiredString(json, 'foreachStepId'),
    failingIterationIndex: _requiredInt(json, 'failingIterationIndex'),
    failedAttemptNumber: _requiredInt(json, 'failedAttemptNumber'),
    timestamp: _timestampFromJson(json),
  );

  @override
  Map<String, dynamic> toJson() => _workflowEventJson({
    'type': 'workflow_serialization_enacted',
    'runId': runId,
    'foreachStepId': foreachStepId,
    'failingIterationIndex': failingIterationIndex,
    'failedAttemptNumber': failedAttemptNumber,
    'timestamp': timestamp.toIso8601String(),
  });

  @override
  String toString() =>
      'WorkflowSerializationEnactedEvent(run: $runId, step: $foreachStepId, '
      'failingIter: $failingIterationIndex, attempt: $failedAttemptNumber)';
}

/// Fired when a workflow step is skipped because its [entryGate] expression
/// evaluated false.
///
/// The cursor advances past the step without pausing the run.
// NOT_ALERTABLE: workflow control-flow telemetry — surfaced via SSE only
final class StepSkippedEvent({
  @override required final String runId,

  /// Identifier of the skipped step.
  required final String stepId,

  /// The entryGate expression that evaluated false.
  required final String reason,

  @override required final DateTime timestamp,
}) extends WorkflowLifecycleEvent {
  factory fromJson(Map<String, dynamic> json) => StepSkippedEvent(
    runId: _requiredString(json, 'runId'),
    stepId: _requiredString(json, 'stepId'),
    reason: _requiredString(json, 'reason'),
    timestamp: _timestampFromJson(json),
  );

  @override
  Map<String, dynamic> toJson() => _workflowEventJson({
    'type': 'step_skipped',
    'runId': runId,
    'stepId': stepId,
    'reason': reason,
    'timestamp': timestamp.toIso8601String(),
  });

  @override
  String toString() => 'StepSkippedEvent(run: $runId, step: $stepId, reason: "$reason")';
}

Map<String, dynamic> _workflowEventJson(Map<String, dynamic> values) => {
  for (final entry in values.entries)
    if (entry.value != null) entry.key: entry.value,
};

String _requiredString(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is String) {
    return value;
  }
  throw FormatException('Expected string field "$key"');
}

String? _optionalString(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value == null) {
    return null;
  }
  if (value is String) {
    return value;
  }
  throw FormatException('Expected string field "$key"');
}

int _requiredInt(Map<String, dynamic> json, String key) {
  final value = _optionalInt(json, key);
  if (value != null) {
    return value;
  }
  throw FormatException('Expected integer field "$key"');
}

int? _optionalInt(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value == null) {
    return null;
  }
  if (value is int) {
    return value;
  }
  if (value is num && value.truncateToDouble() == value) {
    return value.toInt();
  }
  throw FormatException('Expected integer field "$key"');
}

double _requiredDouble(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is double) {
    return value;
  }
  if (value is int) {
    return value.toDouble();
  }
  if (value is num) {
    return value.toDouble();
  }
  throw FormatException('Expected numeric field "$key"');
}

bool _requiredBool(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is bool) {
    return value;
  }
  throw FormatException('Expected boolean field "$key"');
}

List<String> _requiredStringList(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is List) {
    return value.map((entry) {
      if (entry is String) {
        return entry;
      }
      throw FormatException('Expected string list field "$key"');
    }).toList();
  }
  throw FormatException('Expected string list field "$key"');
}

DateTime _timestampFromJson(Map<String, dynamic> json) {
  final value = json['timestamp'];
  if (value == null) {
    return DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  }
  if (value is String) {
    return DateTime.parse(value);
  }
  throw const FormatException('Expected timestamp string field "timestamp"');
}

WorkflowRunStatus _workflowRunStatus(Map<String, dynamic> json, String key) {
  final value = _requiredString(json, key);
  for (final status in WorkflowRunStatus.values) {
    if (status.name == value) {
      return status;
    }
  }
  throw FormatException('Unknown workflow run status "$value"');
}
