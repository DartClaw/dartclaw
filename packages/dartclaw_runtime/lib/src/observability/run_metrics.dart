import 'package:dartclaw_core/dartclaw_core.dart'
    show
        PromptJobRun,
        PromptJobRunDetails,
        PromptJobRunStatus,
        ReviewFeedback,
        ReviewFeedbackResolution,
        ReviewResolverKind,
        Task,
        TaskSessionTokens,
        TaskStatus;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun, workflowRunProjectId;

import '../scheduling/dreaming_policy.dart';
import '../task/task_project_ref.dart' show taskProjectId;
import '../web/session_usage.dart' show SessionUsageRecord;

/// The one-line definition of each run metric, in display order, keyed by its label.
const runMetricDefinitions = <String, String>{
  'Human interventions':
      "Push-backs, rejections and change requests by a person on the task, or on a workflow run's child tasks and "
      'gates; accepts, approvals and agent, MCP or automatic resolutions do not count.',
  'Start → accepted': 'A task from its first move to running until accepted; a workflow run from start to completed.',
  'Tokens':
      'Input (cache reads excluded), output, cache-read and cache-write tokens of every turn, counted the same way for '
      'every provider.',
  'Estimated USD':
      "The provider's own estimate; partial when some turns reported none, \"not reported\" when none did or when a "
      "scheduled fire's session holds more than that fire's one turn.",
};

/// What a metrics row measures: a top-level task, a workflow run with its child tasks, or a prompt-job fire.
enum RunMetricsKind {
  task('task'),
  workflow('workflow'),
  promptJob('prompt_job');

  /// The spelling in the API, the CLI and the report JSON.
  final String wireName;

  new(this.wireName);

  /// The kind spelled [name], or `null` when no kind has that spelling.
  static RunMetricsKind? tryParse(String name) => values.where((value) => value.wireName == name).firstOrNull;
}

/// Selects a report's rows; every set field must match, and [since] and [until] are inclusive.
final class RunMetricsFilter {
  /// Creates a filter; an unset range bound takes its default when the report is built.
  const new({this.since, this.until, this.projectId, this.kind, this.workflow});

  /// Rows created at or after this time; defaults to 30 days before [until].
  final DateTime? since;

  /// Rows created at or before this time; defaults to now.
  final DateTime? until;

  /// Tasks bound to this project and workflow runs whose `PROJECT` is it; prompt-job fires have no project and drop.
  final String? projectId;

  final RunMetricsKind? kind;

  /// Workflow runs whose recorded definition name is this, whether or not the definition still exists; tasks and
  /// prompt-job fires have none and drop.
  final String? workflow;

  /// The range this filter covers at [now], defaults applied.
  ({DateTime since, DateTime until}) rangeAt(DateTime now) {
    final end = until ?? now;
    return (since: since ?? end.subtract(defaultSpan), until: end);
  }

  /// The span an unset [since] covers.
  static const defaultSpan = Duration(days: 30);

  @override
  bool operator ==(Object other) =>
      other is RunMetricsFilter &&
      other.since == since &&
      other.until == until &&
      other.projectId == projectId &&
      other.kind == kind &&
      other.workflow == workflow;

  @override
  int get hashCode => Object.hash(since, until, projectId, kind, workflow);

  @override
  String toString() =>
      'RunMetricsFilter(since: $since, until: $until, projectId: $projectId, kind: $kind, workflow: $workflow)';
}

/// Input, output, cache-read and cache-write token sums.
typedef RunTokens = ({int input, int output, int cacheRead, int cacheWrite});

/// How much of a row's sessions reported a cost estimate.
enum RunUsdState {
  reported('reported'),
  partial('partial'),
  notReported('not_reported');

  /// The spelling in the report JSON.
  final String wireName;

  new(this.wireName);
}

/// A USD estimate; [estimate] is `null` exactly when [state] is [RunUsdState.notReported].
typedef RunUsd = ({RunUsdState state, double? estimate});

/// One row of a run metrics report; a `null` metric reads n/a.
final class RunMetricsRow {
  const new({
    required this.kind,
    required this.id,
    required this.title,
    required this.projectId,
    required this.status,
    required this.createdAt,
    required this.interventions,
    required this.duration,
    required this.tokens,
    required this.usd,
  });

  final RunMetricsKind kind;
  final String id;

  /// A task's title, a workflow run's definition name or a fire's job id.
  final String title;
  final String? projectId;

  /// The record's own status name.
  final String status;

  /// A task's creation, a run's or a fire's start: the time the range selects on.
  final DateTime createdAt;
  final int? interventions;

  /// Start → accepted for a task, start → completed for a workflow run.
  final Duration? duration;
  final RunTokens? tokens;

  /// `null` exactly when [tokens] is.
  final RunUsd? usd;

  /// Serializes the row as the report JSON's `rows` item.
  Map<String, Object?> toJson() => {
    'kind': kind.wireName,
    'id': id,
    'title': title,
    'projectId': projectId,
    'status': status,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'interventions': interventions,
    'durationMs': duration?.inMilliseconds,
    'tokens': tokens == null ? null : _tokensJson(tokens!),
    'usd': switch (usd) {
      null => null,
      (:final state, :final estimate) => {'state': state.wireName, 'estimate': _usdJson(estimate)},
    },
  };
}

/// A metric's total over the rows that have it; [excluded] rows read n/a for it.
typedef RunMetricCount<T> = ({T sum, int counted, int excluded});

/// The totals of a run metrics report.
final class RunMetricsTotals {
  const new({
    required this.runs,
    required this.interventions,
    required this.duration,
    required this.meanDuration,
    required this.tokens,
    required this.usd,
    required this.usdNotReported,
  });

  /// The number of rows.
  final int runs;
  final RunMetricCount<int> interventions;
  final RunMetricCount<Duration> duration;

  /// [duration]'s sum divided by its counted rows, or `null` when it counted none.
  final Duration? meanDuration;
  final RunMetricCount<RunTokens> tokens;

  /// [RunUsdState.reported] when every row with tokens reported, [RunUsdState.notReported] when none did or no row
  /// has tokens, else [RunUsdState.partial].
  final RunUsd usd;

  /// The rows with tokens whose USD is not reported.
  final int usdNotReported;

  /// Serializes the totals as the report JSON's `totals`.
  Map<String, Object?> toJson() => {
    'runs': runs,
    'interventions': {'sum': interventions.sum, 'counted': interventions.counted, 'excluded': interventions.excluded},
    'duration': {
      'sumMs': duration.sum.inMilliseconds,
      'meanMs': meanDuration?.inMilliseconds,
      'counted': duration.counted,
      'excluded': duration.excluded,
    },
    'tokens': {..._tokensJson(tokens.sum), 'counted': tokens.counted, 'excluded': tokens.excluded},
    'usd': {'state': usd.state.wireName, 'estimate': _usdJson(usd.estimate), 'notReported': usdNotReported},
  };
}

/// Interventions, time, tokens and estimated USD per row over one range, newest first, with their totals.
final class RunMetricsReport {
  const new({required this.since, required this.until, required this.rows, required this.totals});

  final DateTime since;
  final DateTime until;
  final List<RunMetricsRow> rows;
  final RunMetricsTotals totals;

  /// Serializes the report for `GET /api/metrics/runs`; times are UTC ISO-8601 and n/a is `null`.
  Map<String, Object?> toJson() => {
    'since': since.toUtc().toIso8601String(),
    'until': until.toUtc().toIso8601String(),
    'rows': [for (final row in rows) row.toJson()],
    'totals': totals.toJson(),
  };
}

/// The records a report covers: its top-level tasks, its workflow runs with their child tasks, and its fires.
final class RunMetricsRecords {
  const new({this.tasks = const [], this.runs = const [], this.childTasks = const {}, this.fires = const []});

  final List<Task> tasks;
  final List<WorkflowRun> runs;

  /// The child tasks of [runs], by run id; they feed their run's row and are never rows of their own.
  final Map<String, List<Task>> childTasks;
  final List<PromptJobRun> fires;

  /// Every task whose turns a row sums: the top-level tasks and the runs' child tasks.
  Iterable<String> get turnTaskIds => [
    for (final task in tasks) task.id,
    for (final children in childTasks.values)
      for (final child in children) child.id,
  ];
}

/// Selects from every loaded record the ones a report over [since]..[until] covers, both bounds inclusive.
///
/// A task belongs by its creation, a run and a fire by their start. A task with a workflow run is a child task: it
/// is never selected itself, only as a child of a selected run. [projectId] keeps tasks bound to it and runs whose
/// `PROJECT` is it, and drops every fire; [kind] keeps only that kind; [workflow] keeps only the runs whose recorded
/// definition name it is.
RunMetricsRecords selectRunMetricsRecords({
  required DateTime since,
  required DateTime until,
  String? projectId,
  RunMetricsKind? kind,
  String? workflow,
  required Iterable<Task> tasks,
  required Iterable<WorkflowRun> runs,
  required Iterable<PromptJobRun> fires,
}) {
  bool inRange(DateTime time) => !time.isBefore(since) && !time.isAfter(until);
  bool wanted(RunMetricsKind rowKind) =>
      (kind == null || kind == rowKind) && (workflow == null || rowKind == RunMetricsKind.workflow);

  final selectedRuns = wanted(.workflow)
      ? [
          for (final run in runs)
            if (inRange(run.startedAt) &&
                (projectId == null || workflowRunProjectId(run) == projectId) &&
                (workflow == null || run.definitionName == workflow))
              run,
        ]
      : const <WorkflowRun>[];
  final runIds = {for (final run in selectedRuns) run.id};
  final childTasks = <String, List<Task>>{};
  final topLevel = <Task>[];
  for (final task in tasks) {
    final runId = task.workflowRunId;
    if (runId != null) {
      if (runIds.contains(runId)) (childTasks[runId] ??= []).add(task);
    } else if (wanted(.task) && inRange(task.createdAt) && (projectId == null || taskProjectId(task) == projectId)) {
      topLevel.add(task);
    }
  }
  return RunMetricsRecords(
    tasks: topLevel,
    runs: selectedRuns,
    childTasks: childTasks,
    fires: wanted(.promptJob) && projectId == null
        ? [
            for (final fire in fires)
              if (inRange(fire.startedAt)) fire,
          ]
        : const [],
  );
}

/// Derives the report over [records], each metric from its own source and nothing stored.
///
/// [firstRunning] maps a top-level task to its first move to running, [turnTokens] are the token sums of the
/// [RunMetricsRecords.turnTaskIds], [feedback] holds at least every review row of the records, [sessionUsage] maps
/// a session id to its `session_cost:` entry, and [promptJobRunsBySession] counts the stored prompt-job runs, in range
/// or not, on each fire's session: a fire's USD reports only when its session has exactly one fire and one turn.
RunMetricsReport deriveRunMetrics(
  RunMetricsRecords records, {
  required DateTime since,
  required DateTime until,
  Map<String, DateTime> firstRunning = const {},
  Iterable<TaskSessionTokens> turnTokens = const [],
  Iterable<ReviewFeedback> feedback = const [],
  Map<String, SessionUsageRecord> sessionUsage = const {},
  Map<String, int> promptJobRunsBySession = const {},
}) {
  final tokensByTask = <String, List<TaskSessionTokens>>{};
  for (final sum in turnTokens) {
    (tokensByTask[sum.taskId] ??= []).add(sum);
  }
  final interventionsByTask = <String, Set<String>>{};
  final interventionsByRun = <String, Set<String>>{};
  for (final row in feedback.where(_isIntervention)) {
    if (row.taskId case final taskId?) (interventionsByTask[taskId] ??= {}).add(row.id);
    if (row.runId case final runId?) (interventionsByRun[runId] ??= {}).add(row.id);
  }

  ({RunTokens? tokens, RunUsd? usd}) consumption(Iterable<String> taskIds) {
    final sums = [for (final id in taskIds) ...?tokensByTask[id]];
    if (sums.isEmpty) return (tokens: null, usd: null);
    return (
      tokens: _sumTokens([
        for (final sum in sums)
          (
            input: sum.inputTokens,
            output: sum.outputTokens,
            cacheRead: sum.cacheReadTokens,
            cacheWrite: sum.cacheWriteTokens,
          ),
      ]),
      usd: _usd({for (final sum in sums) sum.sessionId}, sessionUsage),
    );
  }

  RunMetricsRow taskRow(Task task) {
    final (:tokens, :usd) = consumption([task.id]);
    return RunMetricsRow(
      kind: .task,
      id: task.id,
      title: task.title,
      projectId: taskProjectId(task),
      status: task.status.name,
      createdAt: task.createdAt,
      interventions: interventionsByTask[task.id]?.length ?? 0,
      duration: switch ((task.status, firstRunning[task.id], task.completedAt)) {
        (TaskStatus.accepted, final DateTime start?, final DateTime end?) => end.difference(start),
        _ => null,
      },
      tokens: tokens,
      usd: usd,
    );
  }

  RunMetricsRow runRow(WorkflowRun run) {
    final children = records.childTasks[run.id] ?? const <Task>[];
    final (:tokens, :usd) = consumption([for (final child in children) child.id]);
    return RunMetricsRow(
      kind: .workflow,
      id: run.id,
      title: run.definitionName,
      projectId: workflowRunProjectId(run),
      status: run.status.name,
      createdAt: run.startedAt,
      interventions: {
        ...?interventionsByRun[run.id],
        for (final child in children) ...?interventionsByTask[child.id],
      }.length,
      duration: switch ((run.status, run.completedAt)) {
        (WorkflowRunStatus.completed, final DateTime end?) => end.difference(run.startedAt),
        _ => null,
      },
      tokens: tokens,
      usd: usd,
    );
  }

  RunMetricsRow fireRow(PromptJobRun fire) {
    final settled = fire.status != PromptJobRunStatus.running;
    final details = fire.details;
    final audited = fire.jobId == dreamingJobId;
    final tokens = switch ((settled, audited, details)) {
      (false, _, _) => null,
      (true, false, _) => (
        input: fire.inputTokens,
        output: fire.outputTokens,
        cacheRead: fire.cacheReadTokens,
        cacheWrite: fire.cacheWriteTokens,
      ),
      (
        true,
        true,
        PromptJobRunDetails(
          inputTokens: final input?,
          outputTokens: final output?,
          :final cacheReadTokens,
          :final cacheWriteTokens,
        ),
      ) =>
        (input: input, output: output, cacheRead: cacheReadTokens, cacheWrite: cacheWriteTokens),
      _ => null,
    };
    return RunMetricsRow(
      kind: .promptJob,
      id: fire.id,
      title: fire.jobId,
      projectId: null,
      status: fire.status.name,
      createdAt: fire.startedAt,
      interventions: null,
      duration: null,
      tokens: tokens,
      usd: !settled
          ? null
          : audited
          ? (state: details?.costUsd == null ? .notReported : .reported, estimate: details?.costUsd)
          // A session's cost entry covers every turn in it, and no one fire's share is recorded: a shared session
          // holds other fires' turns, and one carried over from 0.28 holds turns from before fires were recorded.
          // So only a session of one fire and one turn is that fire's cost.
          : promptJobRunsBySession[fire.sessionId] == 1 && sessionUsage[fire.sessionId]?.turnCount == 1
          ? _usd([?fire.sessionId], sessionUsage)
          : (state: .notReported, estimate: null),
    );
  }

  final rows = [...records.tasks.map(taskRow), ...records.runs.map(runRow), ...records.fires.map(fireRow)]
    ..sort(_newestFirst);

  return RunMetricsReport(since: since, until: until, rows: rows, totals: _totals(rows));
}

const _humanResolvers = {ReviewResolverKind.admin, ReviewResolverKind.channel, ReviewResolverKind.unknown};
const _correctiveResolutions = {
  ReviewFeedbackResolution.pushBack,
  ReviewFeedbackResolution.reject,
  ReviewFeedbackResolution.rejected,
  ReviewFeedbackResolution.changesRequested,
};

bool _isIntervention(ReviewFeedback row) =>
    _humanResolvers.contains(row.resolver.kind) && _correctiveResolutions.contains(row.resolution);

int _newestFirst(RunMetricsRow a, RunMetricsRow b) {
  final byTime = b.createdAt.compareTo(a.createdAt);
  return byTime != 0 ? byTime : b.id.compareTo(a.id);
}

/// A session reports when every turn reported cost, is partial when some did, and is unreported otherwise.
RunUsd _usd(Iterable<String> sessionIds, Map<String, SessionUsageRecord> usage) {
  var complete = true;
  var any = false;
  var estimate = 0.0;
  for (final id in sessionIds) {
    final session = usage[id];
    final cost = session?.reportedCostUsd;
    if (session == null || cost == null || session.costReportedTurnCount == 0) {
      complete = false;
      continue;
    }
    any = true;
    estimate += cost;
    if (session.costReportedTurnCount < session.turnCount) complete = false;
  }
  if (!any) return (state: .notReported, estimate: null);
  return (state: complete ? .reported : .partial, estimate: estimate);
}

const RunTokens _noTokens = (input: 0, output: 0, cacheRead: 0, cacheWrite: 0);

RunTokens _sumTokens(Iterable<RunTokens> tokens) => tokens.fold(
  _noTokens,
  (sum, next) => (
    input: sum.input + next.input,
    output: sum.output + next.output,
    cacheRead: sum.cacheRead + next.cacheRead,
    cacheWrite: sum.cacheWrite + next.cacheWrite,
  ),
);

RunMetricsTotals _totals(List<RunMetricsRow> rows) {
  RunMetricCount<T> count<T extends Object>(Iterable<T?> values, T zero, T Function(T, T) add) {
    final counted = values.nonNulls.toList();
    return (sum: counted.fold(zero, add), counted: counted.length, excluded: rows.length - counted.length);
  }

  final duration = count<Duration>(rows.map((row) => row.duration), Duration.zero, (a, b) => a + b);
  final priced = rows.map((row) => row.usd).nonNulls.toList();
  final notReported = priced.where((usd) => usd.state == RunUsdState.notReported).length;
  final estimates = priced.map((usd) => usd.estimate).nonNulls.toList();
  return RunMetricsTotals(
    runs: rows.length,
    interventions: count<int>(rows.map((row) => row.interventions), 0, (a, b) => a + b),
    duration: duration,
    meanDuration: duration.counted == 0 ? null : duration.sum ~/ duration.counted,
    tokens: count<RunTokens>(rows.map((row) => row.tokens), _noTokens, (a, b) => _sumTokens([a, b])),
    usd: estimates.isEmpty
        ? (state: .notReported, estimate: null)
        : (
            state: priced.every((usd) => usd.state == RunUsdState.reported) ? .reported : .partial,
            estimate: estimates.fold<double>(0, (a, b) => a + b),
          ),
    usdNotReported: notReported,
  );
}

Map<String, int> _tokensJson(RunTokens tokens) => {
  'input': tokens.input,
  'output': tokens.output,
  'cacheRead': tokens.cacheRead,
  'cacheWrite': tokens.cacheWrite,
};

/// Rounded to a millionth of a dollar, so summing provider estimates leaves no binary-fraction noise in the JSON.
double? _usdJson(double? estimate) => estimate == null ? null : (estimate * 1e6).roundToDouble() / 1e6;
