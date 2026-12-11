import 'run_origin.dart';
import 'task.dart';
import 'task_artifact.dart';
import 'task_status.dart';

/// Minimal task service contract required by workflow execution.
abstract interface class WorkflowTaskService {
  /// Cancellation whose execution stop is owned by the connected pause request.
  static const connectedPauseTrigger = 'workflow-pause';

  /// Returns the task with [id], or null when missing.
  Future<Task?> get(String id);

  /// Creates a task.
  ///
  /// [origin] is where the task was started, and the only source of its stored origin: an `origin` key in
  /// [configJson] is dropped, and [RunOrigin.unknown] stores none.
  Future<Task> create({
    required String id,
    required String title,
    required String description,
    bool autoStart = false,
    String? goalId,
    String? acceptanceCriteria,
    String? createdBy,
    String? provider,
    String? model,
    String? sessionId,
    String? agentExecutionId,
    String? projectId,
    int? maxTokens,
    String? workflowRunId,
    int? stepIndex,
    int maxRetries = 0,
    Map<String, dynamic> configJson = const {},
    DateTime? now,
    String trigger = 'system',
    RunOrigin origin = RunOrigin.unknown,
  });

  /// Applies a lifecycle transition.
  Future<Task> transition(
    String taskId,
    TaskStatus newStatus, {
    DateTime? now,
    Map<String, dynamic>? configJson,
    String trigger = 'system',
  });

  /// Lists tasks with an optional status filter.
  Future<List<Task>> list({TaskStatus? status});

  /// Lists tasks whose `workflowRunId` is in [runIds], newest first.
  ///
  /// Empty [runIds] returns an empty list.
  Future<List<Task>> listByWorkflowRunIds(Iterable<String> runIds);

  /// Lists artifacts for the task with [taskId].
  Future<List<TaskArtifact>> listArtifacts(String taskId);
}
