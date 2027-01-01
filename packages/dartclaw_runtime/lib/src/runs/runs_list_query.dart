import 'dart:math' as math;

import 'package:dartclaw_core/dartclaw_core.dart'
    show
        ProjectService,
        PromptJobRun,
        PromptJobRunFilter,
        PromptJobRunRepository,
        PromptJobRunStatus,
        RunOrigin,
        Task,
        TaskEventService;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show Project, WorkflowRunStatus;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRunSummary, WorkflowService;

import '../scheduling/dreaming_policy.dart';
import '../task/task_project_ref.dart' show taskProjectId;
import '../task/task_service.dart';
import 'run_status_bucket.dart';

/// What a runs-list row lists.
enum RunKind { task, workflowRun, scheduledRun }

/// One row of the runs list, with the record's own detail page as [href].
final class RunsListRow {
  const new({
    required this.kind,
    required this.id,
    required this.title,
    required this.href,
    required this.status,
    required this.bucket,
    required this.background,
    required this.origin,
    required this.starter,
    required this.startedAt,
    required this.duration,
    required this.ongoing,
    this.projectName,
    this.parentTitle,
    this.approvalStepId,
    this.stepProgress,
    this.dreamingRun,
    this.undelivered = false,
  });

  final RunKind kind;
  final String id;
  final String title;
  final String href;

  /// The record's own status value: a `TaskStatus`, `WorkflowRunStatus` or `PromptJobRunStatus`.
  final Enum status;
  final RunStatusBucket? bucket;

  /// A workflow child task or a scheduled run, listed only with the background toggle on unless it waits on the
  /// operator.
  final bool background;

  /// Where the work came from; a workflow child task reads its run's.
  final RunOrigin origin;

  /// Who started it, or `null` when not recorded.
  final String? starter;

  /// The sort key and the Started column: a task's creation, a run's or a fire's start.
  final DateTime startedAt;

  /// `null` when the record has no duration: a task that never ran, or a finished record with no end time.
  final Duration? duration;

  /// Whether [duration] runs to now because the record has not finished.
  final bool ongoing;

  final String? projectName;

  /// The owning run's title, for a workflow child task whose run is still stored.
  final String? parentTitle;

  /// The step a run awaiting approval waits at.
  final String? approvalStepId;

  /// The 1-based current step of a running run and its step count.
  final ({int current, int total})? stepProgress;

  final PromptJobRun? dreamingRun;

  /// Whether a scheduled run finished with nobody there to receive its result.
  final bool undelivered;
}

/// One page of the runs list.
final class RunsListPage {
  const new({
    required this.rows,
    required this.total,
    required this.page,
    required this.pageCount,
    required this.waitingCount,
    required this.hasAnyRecord,
  });

  final List<RunsListRow> rows;

  /// Rows matching the filter and toggle, across every page.
  final int total;

  /// The page shown, clamped to `1..pageCount`.
  final int page;

  /// At least 1, so an empty list is page 1 of 1.
  final int pageCount;

  /// Every row waiting on the operator, whatever the filter and toggle.
  final int waitingCount;

  /// Whether any task, workflow run or prompt-job run record exists at all.
  final bool hasAnyRecord;
}

/// The runs list over tasks, workflow runs and scheduled prompt-job runs: each absent source contributes nothing.
///
/// Waiting rows come first, then the rest; each group newest first. Tasks, runs and projects are read once per
/// [page]; prompt-job runs only as deep as the page needs.
final class RunsListQuery {
  new({
    TaskService? tasks,
    WorkflowService? workflows,
    PromptJobRunRepository? promptJobRuns,
    ProjectService? projects,
    TaskEventService? taskEvents,
    DateTime Function() now = DateTime.now,
  }) : _tasks = tasks,
       _workflows = workflows,
       _promptJobRuns = promptJobRuns,
       _projects = projects,
       _taskEvents = taskEvents,
       _now = now;

  final TaskService? _tasks;
  final WorkflowService? _workflows;
  final PromptJobRunRepository? _promptJobRuns;
  final ProjectService? _projects;
  final TaskEventService? _taskEvents;
  final DateTime Function() _now;

  /// [PromptJobRunRepository.list] caps each read at this many rows.
  static const _promptChunk = 500;

  /// Tasks in review or interrupted, workflow child tasks included, plus runs awaiting approval or paused; the filter
  /// and toggle play no part.
  ///
  /// Reads only the waiting statuses, since every status change on every open page asks again.
  Future<int> waitingCount() async {
    var count = 0;
    for (final status in waitingOnYouTaskStatuses) {
      count += (await _tasks?.summaries(status: status))?.length ?? 0;
    }
    for (final status in waitingOnYouWorkflowRunStatuses) {
      count += (await _workflows?.summaries(status: status))?.length ?? 0;
    }
    return count;
  }

  /// The [page] of [pageSize] rows matching [status] (every row when `null`), with background rows only when
  /// [background] is set or they wait on the operator.
  Future<RunsListPage> page({RunStatusBucket? status, bool background = false, int page = 1, int pageSize = 25}) async {
    final (tasks, runs) = await _readTasksAndRuns();
    final projectNames = <String, String>{
      for (final project in await _projects?.getAll() ?? const <Project>[]) project.id: project.name,
    };
    final runsById = {for (final run in runs) run.id: run};

    final candidates = [
      for (final task in tasks) _Candidate(task, task.id, task.createdAt, background: task.workflowRunId != null),
      for (final run in runs) _Candidate(run, run.id, run.startedAt, background: false),
    ];
    final waitingCount = _waitingCount(tasks, runs);
    final listed = candidates
        .where((candidate) => _matches(candidate, status: status, background: background))
        .toList();

    final promptJobRuns = _promptJobRuns;
    final promptFilter = PromptJobRunFilter(status: _promptJobStatus(status));
    final promptTotal = promptJobRuns != null && background && status != RunStatusBucket.waitingOnYou
        ? await promptJobRuns.count(promptFilter)
        : 0;

    final total = listed.length + promptTotal;
    final pageCount = math.max(1, (total + pageSize - 1) ~/ pageSize);
    final shown = page.clamp(1, pageCount);
    final start = (shown - 1) * pageSize;
    final end = math.min(start + pageSize, total);

    // Prompt-job runs come newest first, so the first `end` merged rows never need more of them than `end`.
    if (promptJobRuns != null && promptTotal > 0) {
      final wanted = math.min(end, promptTotal);
      final fires = <PromptJobRun>[];
      while (fires.length < wanted) {
        final chunk = await promptJobRuns.list(
          promptFilter,
          limit: math.min(_promptChunk, wanted - fires.length),
          offset: fires.length,
          summary: true,
        );
        if (chunk.isEmpty) break;
        fires.addAll(chunk);
      }
      listed.addAll([for (final fire in fires) _Candidate(fire, fire.id, fire.startedAt, background: true)]);
    }
    listed.sort(_listOrder);
    final slice = listed.sublist(math.min(start, listed.length), math.min(end, listed.length));

    final pageTaskIds = [
      for (final candidate in slice)
        if (candidate.record is Task) candidate.id,
    ];
    final taskEvents = _taskEvents;
    final firstRunning = taskEvents == null || pageTaskIds.isEmpty
        ? const <String, DateTime>{}
        : await taskEvents.firstRunningTimes(pageTaskIds);

    final hasAnyRecord =
        candidates.isNotEmpty ||
        promptTotal > 0 ||
        (promptJobRuns != null && await promptJobRuns.count(const PromptJobRunFilter()) > 0);

    final now = _now();
    return RunsListPage(
      rows: [
        for (final candidate in slice)
          switch (candidate.record) {
            final Task task => _taskRow(task, candidate, firstRunning[task.id], runsById, projectNames, now),
            final WorkflowRunSummary run => _runRow(run, candidate, projectNames, now),
            final PromptJobRun fire => _promptJobRow(fire, candidate, now),
            _ => throw StateError('Unlisted record ${candidate.record.runtimeType}'),
          },
      ],
      total: total,
      page: shown,
      pageCount: pageCount,
      waitingCount: waitingCount,
      hasAnyRecord: hasAnyRecord,
    );
  }

  Future<(List<Task>, List<WorkflowRunSummary>)> _readTasksAndRuns() async =>
      (await _tasks?.summaries() ?? const <Task>[], await _workflows?.summaries() ?? const <WorkflowRunSummary>[]);

  static int _waitingCount(List<Task> tasks, List<WorkflowRunSummary> runs) =>
      [...tasks, ...runs].where((record) => runStatusBucket(record) == RunStatusBucket.waitingOnYou).length;

  static bool _matches(_Candidate candidate, {required RunStatusBucket? status, required bool background}) =>
      (background || !candidate.background || candidate.isWaiting) && (status == null || candidate.bucket == status);

  static PromptJobRunStatus? _promptJobStatus(RunStatusBucket? status) => switch (status) {
    null || RunStatusBucket.waitingOnYou => null,
    RunStatusBucket.running => PromptJobRunStatus.running,
    RunStatusBucket.failed => PromptJobRunStatus.failed,
    RunStatusBucket.completed => PromptJobRunStatus.completed,
  };

  static int _listOrder(_Candidate a, _Candidate b) {
    if (a.isWaiting != b.isWaiting) return a.isWaiting ? -1 : 1;
    final byStart = b.startedAt.compareTo(a.startedAt);
    if (byStart != 0) return byStart;
    final byKind = a.kind.index.compareTo(b.kind.index);
    return byKind != 0 ? byKind : b.id.compareTo(a.id);
  }

  static RunsListRow _taskRow(
    Task task,
    _Candidate candidate,
    DateTime? firstRunning,
    Map<String, WorkflowRunSummary> runsById,
    Map<String, String> projectNames,
    DateTime now,
  ) {
    final runId = task.workflowRunId;
    final run = runId == null ? null : runsById[runId];
    final projectId = taskProjectId(task) ?? run?.projectId;
    final ({Duration? duration, bool ongoing}) timing = switch ((firstRunning, task.status.terminal)) {
      (null, _) => (duration: null, ongoing: false),
      (final DateTime start, false) => (duration: now.difference(start), ongoing: true),
      (final DateTime start, true) => (duration: task.completedAt?.difference(start), ongoing: false),
    };
    return RunsListRow(
      kind: RunKind.task,
      id: task.id,
      title: task.title,
      href: '/tasks/${Uri.encodeComponent(task.id)}',
      status: task.status,
      bucket: candidate.bucket,
      background: candidate.background,
      // A workflow child task stores no origin or creator; its run is the authority for both.
      origin: runId == null ? task.origin : run?.origin ?? RunOrigin.unknown,
      starter: runId == null ? task.createdBy : run?.origin.starter,
      startedAt: candidate.startedAt,
      duration: timing.duration,
      ongoing: timing.ongoing,
      projectName: _projectName(projectId, projectNames),
      parentTitle: run?.definitionName,
    );
  }

  static RunsListRow _runRow(
    WorkflowRunSummary run,
    _Candidate candidate,
    Map<String, String> projectNames,
    DateTime now,
  ) {
    final steps = run.stepCount;
    return RunsListRow(
      kind: RunKind.workflowRun,
      id: run.id,
      title: run.definitionName,
      href: '/workflows/${Uri.encodeComponent(run.id)}',
      status: run.status,
      bucket: candidate.bucket,
      background: false,
      origin: run.origin,
      starter: run.origin.starter,
      startedAt: run.startedAt,
      duration: _span(run.startedAt, run.completedAt, finished: run.status.terminal, now: now),
      ongoing: run.completedAt == null && !run.status.terminal,
      projectName: _projectName(run.projectId, projectNames),
      approvalStepId: run.status == WorkflowRunStatus.awaitingApproval ? run.approvalStepId : null,
      stepProgress: run.status == WorkflowRunStatus.running && steps != null && steps > 0
          ? (current: math.min(run.currentStepIndex + 1, steps), total: steps)
          : null,
    );
  }

  static RunsListRow _promptJobRow(PromptJobRun fire, _Candidate candidate, DateTime now) {
    final running = fire.status == PromptJobRunStatus.running;
    final isDreaming = fire.jobId == dreamingJobId;
    return RunsListRow(
      kind: RunKind.scheduledRun,
      id: fire.id,
      title: isDreaming ? 'Dreaming' : fire.jobId,
      // A fire has no detail page of its own. Its conversation holds the result, and only this row links to it.
      href: switch (fire.sessionId) {
        _ when isDreaming => '/scheduling#dreaming',
        final sessionId? => '/sessions/${Uri.encodeComponent(sessionId)}',
        null => '/scheduling',
      },
      undelivered: fire.undelivered,
      dreamingRun: isDreaming ? fire : null,
      status: fire.status,
      bucket: candidate.bucket,
      background: true,
      origin: const RunOrigin(surface: 'cron'),
      starter: 'scheduler',
      startedAt: fire.startedAt,
      duration: _span(fire.startedAt, fire.endedAt, finished: !running, now: now),
      ongoing: fire.endedAt == null && running,
    );
  }

  /// A finished record with no end time has no duration; an unfinished one runs to [now].
  static Duration? _span(DateTime start, DateTime? end, {required bool finished, required DateTime now}) =>
      end?.difference(start) ?? (finished ? null : now.difference(start));

  /// `_local` is the checkout itself, which the task pages do not name either.
  static String? _projectName(String? projectId, Map<String, String> projectNames) =>
      projectId == null || projectId == '_local' ? null : projectNames[projectId] ?? projectId;
}

final class _Candidate {
  new(this.record, this.id, this.startedAt, {required this.background}) : bucket = runStatusBucket(record);

  final Object record;
  final String id;
  final DateTime startedAt;
  final bool background;
  final RunStatusBucket? bucket;

  RunKind get kind => switch (record) {
    Task() => RunKind.task,
    WorkflowRunSummary() => RunKind.workflowRun,
    PromptJobRun() => RunKind.scheduledRun,
    _ => throw StateError('Unknown run kind'),
  };

  bool get isWaiting => bucket == RunStatusBucket.waitingOnYou;
}
