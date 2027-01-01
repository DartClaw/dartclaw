import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show AgentExecutionRepository, WorkflowRunStatus;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun, WorkflowRunRepository, workflowRunProjectId;

import '../task/task_budget_policy.dart' show lastFailureKindKey;
import '../task/task_project_ref.dart' show taskProjectId;

/// The kinds of trusted signal the improvement workflow reads.
enum ImprovementSignalKind {
  /// A review-feedback row whose resolver is `admin`.
  feedback('feedback'),

  /// A failed workflow run.
  runFailed('run_failed'),

  /// A failed workflow child task.
  stepFailed('step_failed'),

  /// A task's recorded error, without its text.
  taskError('task_error'),

  /// A task put back in the queue to retry.
  taskRetry('task_retry');

  /// The serialized spelling.
  final String wireName;

  new(this.wireName);
}

/// One trusted signal.
///
/// Only a feedback signal carries [text]: failure signals carry their kind, run, step and time, because error text
/// holds harness and tool output.
final class ImprovementSignal {
  /// Creates a signal; [at] is kept in UTC.
  new({
    required this.kind,
    required this.runId,
    this.taskId,
    this.stepId,
    this.resolution,
    this.failureKind,
    this.text,
    required DateTime at,
  }) : at = at.toUtc();

  final ImprovementSignalKind kind;

  /// The workflow run the signal belongs to, or the task itself when it ran alone.
  final String runId;
  final String? taskId;
  final String? stepId;

  /// A feedback row's resolution wire name.
  final String? resolution;

  /// The failure-kind key the host last recorded for the task, where it recorded one.
  final String? failureKind;

  /// A feedback row's text, cut to [ImprovementSignalReader.maxTextLength] characters.
  final String? text;
  final DateTime at;
}

/// One read of a project's trusted signals, oldest first; `truncated` when older ones in the window were left out.
typedef ImprovementSignalBatch = ({List<ImprovementSignal> signals, bool truncated});

/// The improvement workflow's one read path: the owner's `admin` feedback and the host-recorded failures of one
/// project, under a filter no caller can widen.
///
/// It reads through the repositories that own each table and runs no SQL of its own. It never reads turns, workspace
/// files, error text or feedback rows of another resolver kind.
class ImprovementSignalReader {
  /// Creates the reader over the shared task backend's repositories.
  const new(this._runs, this._tasks, this._executions, this._events, this._feedback);

  /// The most signals one read returns.
  static const maxSignals = 500;

  /// The most characters of feedback text one signal carries.
  static const maxTextLength = 2000;

  static const _feedbackPage = 1000;

  final WorkflowRunRepository _runs;
  final TaskRepository _tasks;
  final AgentExecutionRepository _executions;
  final TaskEventService _events;
  final ReviewFeedbackRepository _feedback;

  /// The workflow run whose running step makes the call, from the caller's [taskId], else the running workflow task
  /// whose agent execution has [sessionId].
  ///
  /// `null` when no running workflow task matches, or when the matches span two runs.
  Future<WorkflowRun?> callingRun({String? sessionId, String? taskId}) async {
    final runIds = <String>{};
    if (taskId != null) {
      final task = await _tasks.getById(taskId);
      if (task != null && task.status == TaskStatus.running && task.workflowRunId != null) {
        runIds.add(task.workflowRunId!);
      }
    }
    if (runIds.isEmpty && sessionId != null) {
      final executionIds = {for (final execution in await _executions.list(sessionId: sessionId)) execution.id};
      if (executionIds.isNotEmpty) {
        for (final task in await _tasks.list(status: TaskStatus.running)) {
          final runId = task.workflowRunId;
          if (runId != null && executionIds.contains(task.agentExecutionId)) runIds.add(runId);
        }
      }
    }
    return runIds.length == 1 ? _runs.getById(runIds.single) : null;
  }

  /// The newest [maxSignals] of [projectId]'s signals with `after < at <= until`, oldest first.
  Future<ImprovementSignalBatch> read({
    required String projectId,
    required DateTime after,
    required DateTime until,
  }) async {
    final from = after.toUtc();
    final to = until.toUtc();

    final context = _TaskContext(_tasks, _runs);
    final signals =
        <ImprovementSignal>[
            ...await _feedbackSignals(projectId, from, to),
            for (final run in await _runs.list(status: WorkflowRunStatus.failed))
              if (workflowRunProjectId(run) == projectId)
                ImprovementSignal(
                  kind: ImprovementSignalKind.runFailed,
                  runId: run.id,
                  at: run.completedAt ?? run.updatedAt,
                ),
            for (final task in await _tasks.list(status: TaskStatus.failed))
              if (task.workflowRunId != null && await context.projectOf(task) == projectId)
                context.signal(
                  ImprovementSignalKind.stepFailed,
                  task,
                  at: task.completedAt ?? task.startedAt ?? task.createdAt,
                  failureKind: task.configJson[lastFailureKindKey] as String?,
                ),
            for (final event in await _events.listByKind(TaskEventKind.taskError))
              if (await context.taskIn(event.taskId, projectId) case final task?)
                context.signal(ImprovementSignalKind.taskError, task, at: event.timestamp),
            for (final event in await _events.listByKind(TaskEventKind.statusChanged, detailsContaining: 'retry'))
              if (event.details['trigger'] == 'retry')
                if (await context.taskIn(event.taskId, projectId) case final task?)
                  context.signal(ImprovementSignalKind.taskRetry, task, at: event.timestamp),
          ].where((signal) => signal.at.isAfter(from) && !signal.at.isAfter(to)).toList()
          ..sort((a, b) => a.at.compareTo(b.at));
    final excess = signals.length - maxSignals;
    return excess > 0 ? (signals: signals.sublist(excess), truncated: true) : (signals: signals, truncated: false);
  }

  Future<List<ImprovementSignal>> _feedbackSignals(String projectId, DateTime from, DateTime to) async {
    final rows = <ReviewFeedback>[];
    final filter = ReviewFeedbackFilter(
      projectId: projectId,
      resolverKind: ReviewResolverKind.admin,
      since: from,
      until: to,
    );
    for (var offset = 0; ; offset += _feedbackPage) {
      final page = await _feedback.list(filter, limit: _feedbackPage, offset: offset);
      rows.addAll(page);
      if (page.length < _feedbackPage) break;
    }
    return [
      for (final row in rows)
        if ((row.runId ?? row.taskId) case final runId?)
          ImprovementSignal(
            kind: ImprovementSignalKind.feedback,
            runId: runId,
            taskId: row.taskId,
            stepId: row.stepId,
            resolution: row.resolution.wireName,
            text: row.text.length > maxTextLength ? row.text.substring(0, maxTextLength) : row.text,
            at: row.createdAt,
          ),
    ];
  }
}

/// Resolves tasks and their project once per read: [taskProjectId], else the workflow run's [workflowRunProjectId].
final class _TaskContext {
  new(this._tasks, this._runs);

  final TaskRepository _tasks;
  final WorkflowRunRepository _runs;
  final _taskById = <String, Task?>{};
  final _runById = <String, WorkflowRun?>{};

  Future<String?> projectOf(Task task) async {
    if (taskProjectId(task) case final projectId?) return projectId;
    final runId = task.workflowRunId;
    if (runId == null) return null;
    final run = _runById.containsKey(runId) ? _runById[runId] : _runById[runId] = await _runs.getById(runId);
    return run == null ? null : workflowRunProjectId(run);
  }

  /// The task [taskId] when it still exists and belongs to [projectId]; a deleted task's events are dropped.
  Future<Task?> taskIn(String taskId, String projectId) async {
    final task = _taskById.containsKey(taskId) ? _taskById[taskId] : _taskById[taskId] = await _tasks.getById(taskId);
    return task != null && await projectOf(task) == projectId ? task : null;
  }

  /// A failure signal of [task]. It carries no text.
  ImprovementSignal signal(ImprovementSignalKind kind, Task task, {required DateTime at, String? failureKind}) =>
      ImprovementSignal(
        kind: kind,
        runId: task.workflowRunId ?? task.id,
        taskId: task.id,
        stepId: task.workflowStepExecution?.stepId,
        failureKind: failureKind,
        at: at,
      );
}
