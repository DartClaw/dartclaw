import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show AgentExecutionRepository, WorkflowRunStatus;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun, WorkflowRunRepository, workflowRunProjectId;

import '../task/task_budget_policy.dart' show lastFailureKindKey;
import '../task/task_project_ref.dart' show taskProjectId;

/// The `SINCE` and `UNTIL` bounds an improvement run's [variables] set, in UTC; a blank one is absent.
///
/// The one reader of those variables: the start guard refuses a bad window up front and the signals tool reads it.
/// Throws [FormatException] naming the variable when one is not an ISO-8601 date-time, or when the window does not
/// start before it ends.
({DateTime? since, DateTime? until}) improvementWindowBounds(Map<String, String> variables) {
  DateTime? bound(String variable) {
    final raw = variables[variable]?.trim() ?? '';
    if (raw.isEmpty) return null;
    final parsed = DateTime.tryParse(raw);
    if (parsed == null) throw FormatException('$variable must be an ISO-8601 date-time, got "$raw"');
    return parsed.toUtc();
  }

  final (since, until) = (bound('SINCE'), bound('UNTIL'));
  if (since != null && until != null && !since.isBefore(until)) {
    throw FormatException(
      'The window must start before it ends: SINCE ${variables['SINCE']!.trim()} is not before UNTIL '
      '${variables['UNTIL']!.trim()}',
    );
  }
  return (since: since, until: until);
}

/// One read of a project's trusted signals.
final class ImprovementSignalBatch {
  /// Creates a batch over [signals], oldest first.
  const new({required this.signals, required this.truncated, required this.readUntil, required this.aliases});

  /// At most [ImprovementSignalReader.maxSignals] signals, oldest first.
  final List<ImprovementSignal> signals;

  /// Whether signals inside the window were left for a later read.
  final bool truncated;

  /// The end of what was read: the last supplied signal's time when [truncated], else the window's end.
  final DateTime readUntil;

  /// Workflow child task id → its workflow run id, for the child tasks the signals name.
  final Map<String, String> aliases;

  /// The distinct runs behind [signals], each with its newest signal's time.
  Map<String, CitedRun> get runs {
    final runs = <String, CitedRun>{};
    for (final signal in signals) {
      runs[signal.run.id] = signal.run;
    }
    return runs;
  }
}

/// The improvement workflow's one read path: the owner's `admin` feedback and the host-recorded failures of one
/// project, under a filter no caller can widen.
///
/// It reads through the repositories that own each table and runs no SQL of its own. It never reads turns, workspace
/// files, error text or feedback rows of another resolver kind.
class ImprovementSignalReader {
  /// Creates the reader over the shared task backend's repositories.
  const new(this._runs, this._tasks, this._executions, this._events, this._feedback);

  /// The most signals one read supplies.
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

  /// [projectId]'s signals with `after < at <= until`, oldest first.
  ///
  /// A batch holds at most [maxSignals] signals and never splits the signals of one timestamp.
  Future<ImprovementSignalBatch> read({required String projectId, DateTime? after, required DateTime until}) async {
    final from = after?.toUtc();
    final to = until.toUtc();
    bool inWindow(DateTime at) => (from == null || at.isAfter(from)) && !at.isAfter(to);

    final context = _TaskContext(_tasks, _runs);
    final signals = <ImprovementSignal>[
      ...await _feedbackSignals(projectId, from, to),
      for (final run in await _runs.list(status: WorkflowRunStatus.failed))
        if (workflowRunProjectId(run) == projectId)
          ImprovementSignal(
            id: '${ImprovementSignalKind.runFailed.wireName}:${run.id}',
            kind: ImprovementSignalKind.runFailed,
            run: CitedRun(id: run.id, kind: CitedRunKind.workflow, signalAt: run.completedAt ?? run.updatedAt),
            at: run.completedAt ?? run.updatedAt,
          ),
      for (final task in await _tasks.list(status: TaskStatus.failed))
        if (task.workflowRunId != null && await context.projectOf(task) == projectId)
          context.signal(
            ImprovementSignalKind.stepFailed,
            sourceId: task.id,
            task: task,
            at: task.completedAt ?? task.startedAt ?? task.createdAt,
            failureKind: task.configJson[lastFailureKindKey] as String?,
          ),
      for (final event in await _events.listByKind(TaskEventKind.taskError))
        if (await context.taskIn(event.taskId, projectId) case final task?)
          context.signal(ImprovementSignalKind.taskError, sourceId: event.id, task: task, at: event.timestamp),
      for (final event in await _events.listByKind(TaskEventKind.statusChanged, detailsContaining: 'retry'))
        if (event.details['trigger'] == 'retry')
          if (await context.taskIn(event.taskId, projectId) case final task?)
            context.signal(ImprovementSignalKind.taskRetry, sourceId: event.id, task: task, at: event.timestamp),
    ].where((signal) => inWindow(signal.at)).toList()..sort(_oldestFirst);

    var count = signals.length;
    if (count > maxSignals) {
      count = maxSignals;
      while (count > 0 && signals[count].at == signals[count - 1].at) {
        count--;
      }
      // One timestamp holding more than the cap is supplied whole, so the watermark still moves past it.
      if (count == 0) count = signals.lastIndexWhere((signal) => signal.at == signals.first.at) + 1;
    }
    final supplied = signals.take(count).toList(growable: false);
    final truncated = count < signals.length;
    final aliases = <String, String>{};
    for (final signal in supplied) {
      final taskId = signal.taskId;
      if (taskId != null && signal.run.kind == CitedRunKind.workflow) aliases[taskId] = signal.run.id;
    }
    return ImprovementSignalBatch(
      signals: supplied,
      truncated: truncated,
      readUntil: truncated ? supplied.last.at : to,
      aliases: aliases,
    );
  }

  Future<List<ImprovementSignal>> _feedbackSignals(String projectId, DateTime? from, DateTime to) async {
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
            id: '${ImprovementSignalKind.feedback.wireName}:${row.id}',
            kind: ImprovementSignalKind.feedback,
            run: CitedRun(
              id: runId,
              kind: row.runId == null ? CitedRunKind.task : CitedRunKind.workflow,
              signalAt: row.createdAt,
            ),
            taskId: row.taskId,
            stepId: row.stepId,
            resolution: row.resolution.wireName,
            text: row.text.length > maxTextLength ? row.text.substring(0, maxTextLength) : row.text,
            at: row.createdAt,
          ),
    ];
  }
}

int _oldestFirst(ImprovementSignal a, ImprovementSignal b) {
  final byTime = a.at.compareTo(b.at);
  return byTime != 0 ? byTime : a.id.compareTo(b.id);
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

  /// A failure signal of [task]: its workflow run, or the task itself when it ran alone. It carries no text.
  ImprovementSignal signal(
    ImprovementSignalKind kind, {
    required String sourceId,
    required Task task,
    required DateTime at,
    String? failureKind,
  }) {
    final runId = task.workflowRunId;
    return ImprovementSignal(
      id: '${kind.wireName}:$sourceId',
      kind: kind,
      run: CitedRun(
        id: runId ?? task.id,
        kind: runId == null ? CitedRunKind.task : CitedRunKind.workflow,
        signalAt: at,
      ),
      taskId: task.id,
      stepId: task.workflowStepExecution?.stepId,
      failureKind: failureKind,
      at: at,
    );
  }
}
