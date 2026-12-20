part of 'task_budget_policy.dart';

/// Handles failure transitions and retry loop prevention for task execution.
final class TaskFailureHandler {
  new({required TaskService tasks, TaskEventRecorder? eventRecorder, Logger? log})
    : _tasks = tasks,
      _eventRecorder = eventRecorder,
      _log = log ?? Logger('TaskFailureHandler');

  final TaskService _tasks;
  final TaskEventRecorder? _eventRecorder;
  final Logger _log;

  Future<Task> _markFailed(Task current, String errorSummary) => _tasks.transition(
    current.id,
    TaskStatus.failed,
    configJson: _withErrorSummary(current.configJson, errorSummary),
    expectedVersion: current.version,
  );

  /// [correctCancelled] lets a genuine workflow one-shot failure win over
  /// disposal. A corrected cancellation never authorizes another attempt.
  Future<void> markFailedOrRetry(
    Task task, {
    required String errorSummary,
    required TaskFailureKind kind,
    bool retryable = true,
    bool correctCancelled = false,
  }) async {
    if (errorSummary.isNotEmpty) await _eventRecorder?.recordError(task.id, message: errorSummary);
    try {
      final current = await _tasks.get(task.id);
      if (current == null) return;
      if (current.status.terminal) {
        if (correctCancelled && current.status == TaskStatus.cancelled) await _markFailed(current, errorSummary);
        return;
      }
      if (retryable && current.maxRetries > 0 && current.retryCount < current.maxRetries) {
        if (current.configJson[lastFailureKindKey] == kind.key) {
          _log.info(
            'Task ${task.id}: same failure kind "${kind.key}" on retry '
            '(${current.retryCount + 1}/${current.maxRetries}), failing permanently',
          );
          await _markFailed(current, errorSummary);
          return;
        }
        _log.info('Task ${task.id}: retry ${current.retryCount + 1}/${current.maxRetries}');
        final retryConfigJson = Map<String, dynamic>.from(current.configJson)
          ..['lastError'] = sanitizeErrorSummary(errorSummary)
          ..[lastFailureKindKey] = kind.key;
        final updated = await _tasks.updateFields(
          task.id,
          expectedVersion: current.version,
          retryCount: current.retryCount + 1,
          sessionId: null,
          configJson: retryConfigJson,
        );
        // Use 'retry-in-progress' so listeners can distinguish this transient
        // failed state from a permanent failure (both otherwise use 'system').
        final failed = await _tasks.transition(
          task.id,
          TaskStatus.failed,
          trigger: 'retry-in-progress',
          expectedVersion: updated.version,
        );
        await _tasks.transition(task.id, TaskStatus.queued, trigger: 'retry', expectedVersion: failed.version);
        return;
      }
      await _markFailed(current, errorSummary);
    } catch (error, stackTrace) {
      if (error is! VersionConflictException && error is! StateError) rethrow;
      if (correctCancelled) {
        final latest = await _tasks.get(task.id);
        if (latest != null && latest.status == TaskStatus.cancelled) {
          await _markFailed(latest, errorSummary);
          return;
        }
      }
      _log.warning('Failed to process retry/failure for task ${task.id}: $error', error, stackTrace);
    }
  }

  String sanitizeErrorSummary(String message) {
    final firstLine = message
        .split('\n')
        .map((line) => line.trim())
        .firstWhere((line) => line.isNotEmpty, orElse: () => 'Task execution failed');
    var normalized = firstLine;
    for (final prefix in const [
      'Exception: ',
      'StateError: ',
      'Bad state: ',
      'ArgumentError: ',
      'Invalid argument(s): ',
    ]) {
      if (normalized.startsWith(prefix)) {
        normalized = normalized.substring(prefix.length).trim();
        break;
      }
    }
    normalized = normalized.replaceFirst(RegExp(r'[.]+$'), '').trim();
    if (normalized.isEmpty) normalized = 'Task execution failed';
    if (normalized.length <= 200) return normalized;
    return '${normalized.substring(0, 197).trimRight()}...';
  }

  Map<String, dynamic> _withErrorSummary(Map<String, dynamic> configJson, String errorSummary) =>
      Map<String, dynamic>.from(configJson)..['errorSummary'] = sanitizeErrorSummary(errorSummary);
}
