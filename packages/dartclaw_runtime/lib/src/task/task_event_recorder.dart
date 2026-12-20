import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:uuid/uuid.dart';

/// Centralizes task event recording and EventBus notification.
///
/// Integration points call typed convenience methods instead of manually
/// constructing [TaskEvent] instances. Each method:
/// 1. Constructs a [TaskEvent] with the appropriate kind and details
/// 2. Awaits insertion via [TaskEventService]
/// 3. Fires a [TaskEventCreatedEvent] on the [EventBus]
class TaskEventRecorder {
  final TaskEventService _eventService;
  final EventBus? _eventBus;
  final Uuid _uuid;

  new({required TaskEventService eventService, EventBus? eventBus, Uuid? uuid})
    : _eventService = eventService,
      _eventBus = eventBus,
      _uuid = uuid ?? const Uuid();

  /// Records a task lifecycle status transition.
  Future<void> recordStatusChanged(
    String taskId, {
    required TaskStatus oldStatus,
    required TaskStatus newStatus,
    required String trigger,
  }) async {
    await _record(taskId, TaskEventKind.statusChanged, {
      'oldStatus': oldStatus.name,
      'newStatus': newStatus.name,
      'trigger': trigger,
    });
  }

  /// Records a tool invocation during agent execution.
  Future<void> recordToolCalled(
    String taskId, {
    required String name,
    required bool success,
    int durationMs = 0,
    String? errorType,
    String? context,
  }) async {
    final details = <String, dynamic>{'name': name, 'success': success, 'durationMs': durationMs};
    if (errorType case final value?) {
      details['errorType'] = value;
    }
    if (context case final value?) {
      details['context'] = value;
    }
    await _record(taskId, TaskEventKind.toolCalled, details);
  }

  /// Records an artifact being created and attached to the task.
  Future<void> recordArtifactCreated(String taskId, {required String name, required String kind}) async {
    await _record(taskId, TaskEventKind.artifactCreated, {'name': name, 'kind': kind});
  }

  /// Records that the structured finalization envelope supplied the declared
  /// outputs — the standard agent-step completion path.
  Future<void> recordStructuredOutputFinalizerUsed(
    String taskId, {
    required String stepId,
    required String outputKey,
  }) async {
    await _record(taskId, TaskEventKind.structuredOutputFinalizerUsed, {'stepId': stepId, 'outputKey': outputKey});
  }

  /// Records that a required finalizer envelope was missing or malformed, so the
  /// step is treated as a workflow validation failure.
  Future<void> recordStructuredOutputValidationFailed(
    String taskId, {
    required String stepId,
    required String outputKey,
    required String failureReason,
  }) async {
    await _record(taskId, TaskEventKind.structuredOutputValidationFailed, {
      'stepId': stepId,
      'outputKey': outputKey,
      'failureReason': failureReason,
    });
  }

  /// Records that structured-output extraction fell back to heuristic parsing.
  Future<void> recordStructuredOutputFallbackUsed(
    String taskId, {
    required String stepId,
    required String outputKey,
    required String failureReason,
    String? providerSubtype,
  }) async {
    final details = <String, dynamic>{'stepId': stepId, 'outputKey': outputKey, 'failureReason': failureReason};
    if (providerSubtype case final value?) {
      details['providerSubtype'] = value;
    }
    await _record(taskId, TaskEventKind.structuredOutputFallbackUsed, details);
  }

  /// Records a push-back from review with a comment.
  Future<void> recordPushBack(String taskId, {required String comment}) async {
    await _record(taskId, TaskEventKind.pushBack, {'comment': comment});
  }

  /// Records a token consumption update after a completed turn.
  Future<void> recordTokenUpdate(
    String taskId, {
    required int inputTokens,
    required int outputTokens,
    bool tokenUsageComplete = false,
    int cacheReadTokens = 0,
    int cacheWriteTokens = 0,
  }) async {
    await _record(taskId, TaskEventKind.tokenUpdate, {
      'inputTokens': inputTokens,
      'outputTokens': outputTokens,
      'tokenUsageComplete': tokenUsageComplete,
      if (cacheReadTokens > 0) 'cacheReadTokens': cacheReadTokens,
      if (cacheWriteTokens > 0) 'cacheWriteTokens': cacheWriteTokens,
    });
  }

  /// Records an error that occurred during task execution.
  Future<void> recordError(String taskId, {required String message}) async {
    await _record(taskId, TaskEventKind.taskError, {'message': message});
  }

  /// Records a context compaction that occurred during agent execution.
  Future<void> recordCompaction(
    String taskId, {
    required String trigger,
    required String sessionId,
    int? preTokens,
    int? postTokens,
    String? contextId,
  }) async {
    final details = <String, dynamic>{'trigger': trigger, 'sessionId': sessionId};
    if (preTokens != null) details['preTokens'] = preTokens;
    if (postTokens != null) details['postTokens'] = postTokens;
    if (contextId != null) details['contextId'] = contextId;
    await _record(taskId, TaskEventKind.compaction, details);
  }

  Future<void> _record(String taskId, TaskEventKind kind, Map<String, dynamic> details) async {
    final event = TaskEvent(id: _uuid.v4(), taskId: taskId, timestamp: DateTime.now(), kind: kind, details: details);
    await _eventService.insert(event);
    _eventBus?.fireAfterCommit(
      TaskEventCreatedEvent(
        taskId: taskId,
        eventId: event.id,
        kind: kind.name,
        details: details,
        timestamp: event.timestamp,
      ),
    );
  }
}
