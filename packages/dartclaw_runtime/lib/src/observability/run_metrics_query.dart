import 'package:dartclaw_core/dartclaw_core.dart'
    show
        KvService,
        PromptJobRun,
        PromptJobRunFilter,
        PromptJobRunRepository,
        ReviewFeedbackFilter,
        ReviewFeedbackRepository,
        TaskEventService,
        TaskRepository,
        TurnTraceService;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRunRepository;

import '../web/session_usage.dart';
import 'run_metrics.dart';

/// Builds run metrics reports from the stored records, reading each source once per report and writing nothing.
class RunMetricsQuery {
  /// Creates the query over the hosted repositories; [now] anchors the default range.
  new({
    required TaskRepository tasks,
    required WorkflowRunRepository runs,
    required PromptJobRunRepository promptJobRuns,
    required TaskEventService taskEvents,
    required TurnTraceService turns,
    required ReviewFeedbackRepository feedback,
    required KvService kv,
    DateTime Function() now = DateTime.now,
  }) : _tasks = tasks,
       _runs = runs,
       _promptJobRuns = promptJobRuns,
       _taskEvents = taskEvents,
       _turns = turns,
       _feedback = feedback,
       _kv = kv,
       _now = now;

  final TaskRepository _tasks;
  final WorkflowRunRepository _runs;
  final PromptJobRunRepository _promptJobRuns;
  final TaskEventService _taskEvents;
  final TurnTraceService _turns;
  final ReviewFeedbackRepository _feedback;
  final KvService _kv;
  final DateTime Function() _now;

  /// Both repositories cap or page a listing; this is the page size read until a short page.
  static const _page = 500;

  /// The report over every row [filter] selects, with no paging.
  Future<RunMetricsReport> run(RunMetricsFilter filter) async {
    final (:since, :until) = filter.rangeAt(_now());
    final kind = filter.kind;
    // Tasks and runs are filtered in Dart: their stored times are local text without an offset, and a run's child
    // tasks are read whatever their own creation time.
    final records = selectRunMetricsRecords(
      since: since,
      until: until,
      projectId: filter.projectId,
      kind: kind,
      workflow: filter.workflow,
      tasks: kind == RunMetricsKind.promptJob ? const [] : await _tasks.list(),
      runs: kind == null || kind == RunMetricsKind.workflow ? await _runs.list() : const [],
      fires: (kind == null || kind == RunMetricsKind.promptJob) && filter.projectId == null && filter.workflow == null
          ? await _pages(
              (offset) => _promptJobRuns.list(
                PromptJobRunFilter(since: since, until: until),
                limit: _page,
                offset: offset,
              ),
            )
          : const <PromptJobRun>[],
    );
    final turnTokens = await _turns.taskSessionTokens(records.turnTaskIds);
    final sessionIds = {for (final sum in turnTokens) sum.sessionId, for (final fire in records.fires) ?fire.sessionId};
    return deriveRunMetrics(
      records,
      since: since,
      until: until,
      firstRunning: await _taskEvents.firstRunningTimes(records.tasks.map((task) => task.id)),
      turnTokens: turnTokens,
      // A row's feedback is never older than the row, so the range's start bounds it.
      feedback: records.tasks.isEmpty && records.runs.isEmpty
          ? const []
          : await _pages(
              (offset) => _feedback.list(
                ReviewFeedbackFilter(since: since),
                limit: _page,
                offset: offset,
              ),
            ),
      sessionUsage: {for (final id in sessionIds) id: await readSessionUsage(_kv, id)},
      promptJobRunsBySession: await _promptJobRuns.countBySession([for (final fire in records.fires) ?fire.sessionId]),
    );
  }

  static Future<List<T>> _pages<T>(Future<List<T>> Function(int offset) page) async {
    final all = <T>[];
    while (true) {
      final next = await page(all.length);
      all.addAll(next);
      if (next.length < _page) return all;
    }
  }
}
