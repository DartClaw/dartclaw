import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_runtime/src/observability/run_metrics.dart';
import 'package:dartclaw_runtime/src/web/session_usage.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun;
import 'package:test/test.dart';

final _day = DateTime.utc(2026, 11, 20);
DateTime _at(int hour, [int minute = 0]) => _day.add(Duration(hours: hour, minutes: minute));

final _since = _at(0);
final _until = _at(23);

Task _task(
  String id, {
  TaskStatus status = TaskStatus.accepted,
  DateTime? createdAt,
  DateTime? startedAt,
  DateTime? completedAt,
  String? projectId,
  String? runId,
  String title = 'Task',
}) => Task(
  id: id,
  title: title,
  description: '',
  status: status,
  createdAt: createdAt ?? _at(9, 59),
  startedAt: startedAt,
  completedAt: completedAt ?? (status.terminal ? _at(10, 40) : null),
  projectId: projectId,
  workflowRunId: runId,
);

WorkflowRun _run(
  String id, {
  WorkflowRunStatus status = WorkflowRunStatus.completed,
  DateTime? startedAt,
  DateTime? completedAt,
  String? project,
  String definition = 'implement-story',
}) {
  final start = startedAt ?? _at(11);
  return WorkflowRun(
    id: id,
    definitionName: definition,
    status: status,
    variablesJson: {'PROJECT': ?project},
    startedAt: start,
    updatedAt: completedAt ?? start,
    completedAt: completedAt ?? (status.terminal ? _at(11, 30) : null),
  );
}

PromptJobRun _fire(
  String id, {
  String jobId = 'daily-summary',
  PromptJobRunStatus status = PromptJobRunStatus.completed,
  DateTime? startedAt,
  String? sessionId,
  RunTokens tokens = (input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
}) => PromptJobRun(
  id: id,
  jobId: jobId,
  startedAt: startedAt ?? _at(8),
  status: status,
  sessionId: sessionId,
  inputTokens: tokens.input,
  outputTokens: tokens.output,
  cacheReadTokens: tokens.cacheRead,
  cacheWriteTokens: tokens.cacheWrite,
);

var _feedbackIds = 0;
ReviewFeedback _feedback(
  ReviewResolverKind resolver,
  ReviewFeedbackResolution resolution, {
  String? taskId,
  String? runId,
  String? stepId,
}) => ReviewFeedback(
  id: 'feedback-${_feedbackIds++}',
  taskId: taskId,
  runId: runId,
  stepId: stepId,
  resolution: resolution,
  resolver: ReviewResolver(kind: resolver, surface: 'web'),
  createdAt: _at(12),
);

TaskSessionTokens _turns(String taskId, String sessionId, RunTokens tokens, {String provider = 'claude'}) =>
    TaskSessionTokens(
      taskId: taskId,
      sessionId: sessionId,
      provider: provider,
      inputTokens: tokens.input,
      outputTokens: tokens.output,
      cacheReadTokens: tokens.cacheRead,
      cacheWriteTokens: tokens.cacheWrite,
    );

/// A `session_cost:` entry with [reported] of [turns] turns reporting [usd] in all.
SessionUsageRecord _cost({required int turns, required int reported, double? usd}) => (
  inputTokens: null,
  outputTokens: null,
  cachedInputTokens: null,
  effectiveTokens: null,
  estimatedCostUsd: reported == turns ? usd : null,
  reportedCostUsd: usd,
  turnCount: turns,
  costReportedTurnCount: reported,
  provider: 'claude',
);

RunMetricsReport _report({
  List<Task> tasks = const [],
  List<WorkflowRun> runs = const [],
  List<PromptJobRun> fires = const [],
  Map<String, DateTime> firstRunning = const {},
  List<TaskSessionTokens> turnTokens = const [],
  List<ReviewFeedback> feedback = const [],
  Map<String, SessionUsageRecord> sessionUsage = const {},
  String? projectId,
  RunMetricsKind? kind,
  String? workflow,
}) => deriveRunMetrics(
  selectRunMetricsRecords(
    since: _since,
    until: _until,
    projectId: projectId,
    kind: kind,
    workflow: workflow,
    tasks: tasks,
    runs: runs,
    fires: fires,
  ),
  since: _since,
  until: _until,
  firstRunning: firstRunning,
  turnTokens: turnTokens,
  feedback: feedback,
  sessionUsage: sessionUsage,
  // Counted over every fire passed, out-of-range ones included, as the repository counts every stored record.
  promptJobRunsBySession: {
    for (final id in fires.map((fire) => fire.sessionId).nonNulls)
      id: fires.where((other) => other.sessionId == id).length,
  },
);

RunMetricsRow _row(RunMetricsReport report, String id) => report.rows.singleWhere((row) => row.id == id);

void main() {
  test('only corrective resolutions by a person count as interventions', () {
    final report = _report(
      tasks: [
        _task('task'),
        _task('child', runId: 'run'),
        _task('backfilled-child', runId: 'run'),
      ],
      runs: [_run('run')],
      feedback: [
        _feedback(.admin, .pushBack, taskId: 'task'),
        _feedback(.channel, .reject, taskId: 'task'),
        _feedback(.unknown, .pushBack, taskId: 'task'),
        _feedback(.agent, .pushBack, taskId: 'task'),
        _feedback(.mcp, .pushBack, taskId: 'task'),
        _feedback(.system, .accept, taskId: 'task'),
        _feedback(.channel, .pushBack, taskId: 'child', runId: 'run'),
        _feedback(.unknown, .pushBack, taskId: 'backfilled-child'),
        _feedback(.admin, .changesRequested, runId: 'run', stepId: 'gate'),
        _feedback(.admin, .rejected, runId: 'run', stepId: 'gate'),
        _feedback(.system, .approved, runId: 'run', stepId: 'gate'),
        _feedback(.admin, .approved, runId: 'run', stepId: 'gate'),
        _feedback(.system, .accept, taskId: 'child', runId: 'run'),
        _feedback(.admin, .pushBack, taskId: 'unrelated'),
      ],
    );

    expect(_row(report, 'task').interventions, 3);
    expect(_row(report, 'run').interventions, 4);
    expect(report.totals.interventions, (sum: 7, counted: 2, excluded: 0));
  });

  test('a task and a workflow run are measured end to end, the child task summed into its run', () {
    final report = _report(
      tasks: [
        _task('task', projectId: 'acme', title: 'Add retry to sync', startedAt: _at(10, 20)),
        _task('child', runId: 'run', createdAt: _at(11, 1)),
      ],
      runs: [_run('run', project: 'acme')],
      firstRunning: {'task': _at(10)},
      turnTokens: [
        _turns('task', 's1', (input: 1000, output: 200, cacheRead: 500, cacheWrite: 50)),
        _turns('task', 's2', (input: 2000, output: 300, cacheRead: 0, cacheWrite: 0)),
        _turns('child', 's3', (input: 4000, output: 600, cacheRead: 1000, cacheWrite: 0)),
      ],
      feedback: [
        _feedback(.admin, .pushBack, taskId: 'task'),
        _feedback(.channel, .changesRequested, runId: 'run', stepId: 'gate'),
        _feedback(.channel, .approved, runId: 'run', stepId: 'gate'),
        _feedback(.system, .accept, taskId: 'child', runId: 'run'),
      ],
      sessionUsage: {
        's1': _cost(turns: 1, reported: 1, usd: 0.10),
        's2': _cost(turns: 1, reported: 1, usd: 0.05),
        's3': _cost(turns: 1, reported: 1, usd: 0.20),
      },
    );

    expect(report.rows.map((row) => row.id), ['run', 'task']);
    final [run, task] = report.rows;
    expect(
      (run.kind, run.title, run.projectId, run.status, run.interventions, run.duration, run.tokens, run.usd?.state),
      (
        RunMetricsKind.workflow,
        'implement-story',
        'acme',
        'completed',
        1,
        const Duration(minutes: 30),
        (input: 4000, output: 600, cacheRead: 1000, cacheWrite: 0),
        RunUsdState.reported,
      ),
    );
    expect(run.usd!.estimate, closeTo(0.20, 1e-9));
    expect(
      (task.kind, task.title, task.interventions, task.duration, task.tokens, task.usd?.state),
      (
        RunMetricsKind.task,
        'Add retry to sync',
        1,
        const Duration(minutes: 40),
        (input: 3000, output: 500, cacheRead: 500, cacheWrite: 50),
        RunUsdState.reported,
      ),
    );
    expect(task.usd!.estimate, closeTo(0.15, 1e-9));

    final totals = report.totals;
    expect(totals.runs, 2);
    expect(totals.interventions, (sum: 2, counted: 2, excluded: 0));
    expect(totals.duration, (sum: const Duration(minutes: 70), counted: 2, excluded: 0));
    expect(totals.meanDuration, const Duration(minutes: 35));
    expect(totals.tokens, (sum: (input: 7000, output: 1100, cacheRead: 1500, cacheWrite: 50), counted: 2, excluded: 0));
    expect((totals.usd.state, totals.usdNotReported), (RunUsdState.reported, 0));
    expect(totals.usd.estimate, closeTo(0.35, 1e-9));
  });

  test('a pushed-back task measures from its first move to running, never from its overwritten startedAt', () {
    final report = _report(
      tasks: [_task('task', startedAt: _at(10, 30), completedAt: _at(10, 45))],
      firstRunning: {'task': _at(10)},
    );

    expect(_row(report, 'task').duration, const Duration(minutes: 45));
  });

  test('a missing input makes that metric alone n/a, and each total says how many it left out', () {
    final report = _report(
      tasks: [
        _task('in-review', status: TaskStatus.review),
        _task('no-turns', createdAt: _at(9, 58)),
        _task('never-ran', createdAt: _at(9, 57)),
      ],
      runs: [
        _run('running', status: WorkflowRunStatus.running),
        _run('failed', status: WorkflowRunStatus.failed, startedAt: _at(11, 5)),
      ],
      firstRunning: {'in-review': _at(10), 'no-turns': _at(10)},
      turnTokens: [
        _turns('in-review', 's1', (input: 10, output: 1, cacheRead: 0, cacheWrite: 0)),
        _turns('never-ran', 's2', (input: 20, output: 2, cacheRead: 0, cacheWrite: 0)),
      ],
      feedback: [
        _feedback(.admin, .pushBack, taskId: 'in-review'),
        _feedback(.admin, .changesRequested, runId: 'failed', stepId: 'gate'),
      ],
    );

    final inReview = _row(report, 'in-review');
    expect((inReview.duration, inReview.tokens?.input, inReview.interventions), (null, 10, 1));
    final neverRan = _row(report, 'never-ran');
    expect((neverRan.duration, neverRan.tokens?.input, neverRan.interventions), (null, 20, 0));
    final noTurns = _row(report, 'no-turns');
    expect((noTurns.duration, noTurns.tokens, noTurns.usd), (const Duration(minutes: 40), null, null));
    for (final id in ['running', 'failed']) {
      expect((_row(report, id).duration, _row(report, id).tokens), (null, null), reason: id);
    }
    expect(_row(report, 'failed').interventions, 1);

    final totals = report.totals;
    expect(totals.duration, (sum: const Duration(minutes: 40), counted: 1, excluded: 4));
    expect(totals.meanDuration, const Duration(minutes: 40));
    expect(totals.tokens, (sum: (input: 30, output: 3, cacheRead: 0, cacheWrite: 0), counted: 2, excluded: 3));
    expect(totals.interventions, (sum: 2, counted: 5, excluded: 0));
  });

  test('audited Dreaming metrics use reported usage and preserve unknown values', () {
    final report = _report(
      fires: [
        PromptJobRun(
          id: 'measured',
          jobId: 'dreaming',
          startedAt: _at(8),
          status: PromptJobRunStatus.completed,
          details: PromptJobRunDetails(
            PromptJobOutcome.reviewed,
            calls: 1,
            reviewed: 1,
            proposals: 0,
            inputTokens: 34,
            outputTokens: 12,
            costUsd: 0.0012,
          ),
        ),
        PromptJobRun(
          id: 'unmeasured',
          jobId: 'dreaming',
          startedAt: _at(8),
          status: PromptJobRunStatus.completed,
          details: PromptJobRunDetails(PromptJobOutcome.deferred, calls: 1, reviewed: 0, proposals: 0),
        ),
      ],
    );
    expect(_row(report, 'measured').tokens, (input: 34, output: 12, cacheRead: 0, cacheWrite: 0));
    expect(_row(report, 'measured').usd?.estimate, 0.0012);
    expect(_row(report, 'unmeasured').tokens, isNull);
    expect(_row(report, 'unmeasured').usd?.estimate, isNull);
  });

  test('a prompt-job fire shows tokens only, and none while it is running', () {
    final report = _report(
      fires: [
        _fire('done', sessionId: 'cron-1', tokens: (input: 1000, output: 200, cacheRead: 500, cacheWrite: 50)),
        _fire(
          'busy',
          jobId: 'heartbeat',
          status: PromptJobRunStatus.running,
          startedAt: _at(8, 5),
          sessionId: 'cron-2',
          tokens: (input: 5, output: 5, cacheRead: 0, cacheWrite: 0),
        ),
      ],
      sessionUsage: {
        'cron-1': _cost(turns: 1, reported: 1, usd: 0.02),
        'cron-2': _cost(turns: 1, reported: 1, usd: 0.01),
      },
    );

    final done = _row(report, 'done');
    expect(
      (done.kind, done.title, done.interventions, done.duration, done.tokens, done.usd?.state),
      (
        RunMetricsKind.promptJob,
        'daily-summary',
        null,
        null,
        (input: 1000, output: 200, cacheRead: 500, cacheWrite: 50),
        RunUsdState.reported,
      ),
    );
    expect(done.usd!.estimate, closeTo(0.02, 1e-9));
    final busy = _row(report, 'busy');
    expect((busy.interventions, busy.duration, busy.tokens, busy.usd), (null, null, null, null));
    expect(report.totals.interventions, (sum: 0, counted: 0, excluded: 2));
    expect(report.totals.duration, (sum: Duration.zero, counted: 0, excluded: 2));
    expect(report.totals.meanDuration, isNull);
  });

  test('a fire sharing its session with another fire, in range or not, reads USD not reported', () {
    final report = _report(
      fires: [
        _fire('shared-1', sessionId: 'cron-shared', startedAt: _at(8)),
        _fire('shared-2', sessionId: 'cron-shared', startedAt: _at(9)),
        _fire('with-old', sessionId: 'cron-mixed', startedAt: _at(10)),
        _fire('old', sessionId: 'cron-mixed', startedAt: _since.subtract(const Duration(days: 1))),
        _fire('own', sessionId: 'per-fire', startedAt: _at(11)),
      ],
      sessionUsage: {
        'cron-shared': _cost(turns: 2, reported: 2, usd: 0.02),
        'cron-mixed': _cost(turns: 2, reported: 2, usd: 0.04),
        'per-fire': _cost(turns: 1, reported: 1, usd: 0.01),
      },
    );

    for (final id in ['shared-1', 'shared-2', 'with-old']) {
      expect(_row(report, id).usd, (state: RunUsdState.notReported, estimate: null), reason: id);
    }
    expect(_row(report, 'own').usd!.state, RunUsdState.reported);
    expect(_row(report, 'own').usd!.estimate, closeTo(0.01, 1e-9));
    expect((report.totals.usd.state, report.totals.usdNotReported), (RunUsdState.partial, 3));
    expect(report.totals.usd.estimate, closeTo(0.01, 1e-9));
  });

  test('a lone fire on a session holding older turns, as after an upgrade from 0.28, reads USD not reported', () {
    final report = _report(
      fires: [_fire('first-recorded', sessionId: 'cron-history', startedAt: _at(8))],
      sessionUsage: {'cron-history': _cost(turns: 40, reported: 40, usd: 3.20)},
    );

    expect(_row(report, 'first-recorded').usd, (state: RunUsdState.notReported, estimate: null));
    expect((report.totals.usd.state, report.totals.usdNotReported), (RunUsdState.notReported, 1));
  });

  test('USD is never a made-up zero: partial and not reported are marked, and the total says so', () {
    final report = _report(
      tasks: [
        _task('claude-child', runId: 'run'),
        _task('codex-child', runId: 'run'),
        _task('codex-task', createdAt: _at(9, 50)),
        _task('partial-task', createdAt: _at(9, 40)),
      ],
      runs: [_run('run')],
      turnTokens: [
        _turns('claude-child', 'claude-session', (input: 100, output: 10, cacheRead: 0, cacheWrite: 0)),
        _turns('codex-child', 'codex-session', (
          input: 200,
          output: 20,
          cacheRead: 5,
          cacheWrite: 0,
        ), provider: 'codex'),
        _turns('codex-task', 'codex-only', (input: 50, output: 5, cacheRead: 0, cacheWrite: 0), provider: 'codex'),
        _turns('partial-task', 'two-of-three', (input: 30, output: 3, cacheRead: 0, cacheWrite: 0)),
      ],
      sessionUsage: {
        'claude-session': _cost(turns: 2, reported: 2, usd: 0.40),
        'codex-session': _cost(turns: 3, reported: 0),
        'codex-only': _cost(turns: 1, reported: 0),
        'two-of-three': _cost(turns: 3, reported: 2, usd: 0.03),
      },
    );

    final run = _row(report, 'run');
    expect(run.tokens, (input: 300, output: 30, cacheRead: 5, cacheWrite: 0));
    expect(run.usd!.state, RunUsdState.partial);
    expect(run.usd!.estimate, closeTo(0.40, 1e-9));
    expect(_row(report, 'codex-task').usd, (state: RunUsdState.notReported, estimate: null));
    expect(_row(report, 'partial-task').usd!.state, RunUsdState.partial);
    expect(_row(report, 'partial-task').usd!.estimate, closeTo(0.03, 1e-9));
    expect((report.totals.usd.state, report.totals.usdNotReported), (RunUsdState.partial, 1));
    expect(report.totals.usd.estimate, closeTo(0.43, 1e-9));
    expect(report.toJson()['totals'], containsPair('usd', {'state': 'partial', 'estimate': 0.43, 'notReported': 1}));
  });

  test('a session with no cost entry reads not reported, and so does a total with no estimate at all', () {
    final report = _report(
      tasks: [_task('task')],
      turnTokens: [_turns('task', 'no-entry', (input: 1, output: 1, cacheRead: 0, cacheWrite: 0))],
    );

    expect(_row(report, 'task').usd, (state: RunUsdState.notReported, estimate: null));
    expect(report.totals.usd, (state: RunUsdState.notReported, estimate: null));
    expect(report.totals.usdNotReported, 1);
  });

  test('a range no row matches totals USD as not reported, never a zero', () {
    final report = _report(
      tasks: [_task('task', projectId: 'acme')],
      projectId: 'other',
    );

    expect(report.rows, isEmpty);
    expect(report.totals.usd, (state: RunUsdState.notReported, estimate: null));
    expect(
      report.toJson()['totals'],
      containsPair('usd', {'state': 'not_reported', 'estimate': null, 'notReported': 0}),
    );
  });

  test('rows are top-level tasks, runs and fires in range, newest first with the id tie-break', () {
    final report = _report(
      tasks: [
        _task('task-b', createdAt: _at(10)),
        _task('task-a', createdAt: _at(10)),
        _task('child', runId: 'run', createdAt: _at(12)),
        _task('orphan-child', runId: 'gone', createdAt: _at(12)),
        _task('before', createdAt: _since.subtract(const Duration(microseconds: 1))),
        _task('at-since', createdAt: _since),
        _task('at-until', createdAt: _until),
        _task('after', createdAt: _until.add(const Duration(microseconds: 1))),
      ],
      runs: [
        _run('run', startedAt: _at(11)),
        _run('late-run', startedAt: _until.add(const Duration(seconds: 1))),
      ],
      fires: [_fire('fire', startedAt: _at(10))],
    );

    expect(report.rows.map((row) => row.id), ['at-until', 'run', 'task-b', 'task-a', 'fire', 'at-since']);
  });

  test('a project keeps its tasks and runs and drops every fire; a kind keeps only that kind', () {
    final tasks = [_task('acme-task', projectId: 'acme'), _task('other-task', projectId: 'other')];
    final runs = [_run('acme-run', project: 'acme'), _run('other-run')];
    final fires = [_fire('fire')];
    List<String> ids({String? projectId, RunMetricsKind? kind}) => _report(
      tasks: tasks,
      runs: runs,
      fires: fires,
      projectId: projectId,
      kind: kind,
    ).rows.map((row) => row.id).toList();

    expect(ids(projectId: 'acme'), unorderedEquals(['acme-task', 'acme-run']));
    expect(ids(kind: .task), unorderedEquals(['acme-task', 'other-task']));
    expect(ids(kind: .workflow), unorderedEquals(['acme-run', 'other-run']));
    expect(ids(kind: .promptJob), ['fire']);
    expect(ids(projectId: 'acme', kind: .promptJob), isEmpty);
  });

  test('a workflow name keeps only runs of that recorded definition, totals over them, and drops tasks and fires', () {
    final report = _report(
      tasks: [
        _task('task'),
        _task('story-child', runId: 'story', createdAt: _at(11, 1)),
        _task('plan-child', runId: 'plan', createdAt: _at(11, 1)),
      ],
      // No definition registry takes part: `retired-flow` stands for a definition deleted since its run.
      runs: [
        _run('story', startedAt: _at(11)),
        _run('plan', definition: 'plan-and-implement', startedAt: _at(12)),
        _run('retired', definition: 'retired-flow', startedAt: _at(13)),
      ],
      fires: [_fire('fire')],
      turnTokens: [
        _turns('task', 's-task', (input: 1, output: 1, cacheRead: 0, cacheWrite: 0)),
        _turns('story-child', 's-story', (input: 100, output: 10, cacheRead: 0, cacheWrite: 0)),
        _turns('plan-child', 's-plan', (input: 7000, output: 700, cacheRead: 0, cacheWrite: 0)),
      ],
      feedback: [
        _feedback(.admin, .pushBack, taskId: 'story-child', runId: 'story'),
        _feedback(.admin, .reject, taskId: 'plan-child', runId: 'plan'),
        _feedback(.admin, .pushBack, taskId: 'task'),
      ],
      workflow: 'implement-story',
    );

    expect(report.rows.map((row) => (row.kind, row.id)), [(RunMetricsKind.workflow, 'story')]);
    expect(report.totals.runs, 1);
    expect(report.totals.interventions.sum, 1);
    expect(report.totals.tokens.sum, (input: 100, output: 10, cacheRead: 0, cacheWrite: 0));
    expect(report.totals.duration.sum, const Duration(minutes: 30));

    final retired = _report(
      runs: [_run('retired', definition: 'retired-flow')],
      workflow: 'retired-flow',
    );
    expect(retired.rows.map((row) => row.id), ['retired']);
    expect(_report(tasks: [_task('task')], fires: [_fire('fire')], workflow: 'unknown').rows, isEmpty);
  });

  test('the workflow name takes part in filter equality and toString', () {
    expect(const RunMetricsFilter(workflow: 'implement-story'), const RunMetricsFilter(workflow: 'implement-story'));
    expect(
      const RunMetricsFilter(workflow: 'implement-story').hashCode,
      const RunMetricsFilter(workflow: 'implement-story').hashCode,
    );
    expect(const RunMetricsFilter(workflow: 'implement-story'), isNot(const RunMetricsFilter()));
    expect(const RunMetricsFilter(workflow: 'implement-story').toString(), contains('workflow: implement-story'));
  });

  test('toJson fixes the report keys, uses null for n/a and writes times in UTC', () {
    final local = DateTime(2026, 11, 20, 14);
    final report = deriveRunMetrics(
      RunMetricsRecords(
        tasks: [_task('task', status: TaskStatus.review, createdAt: local, projectId: 'acme')],
      ),
      since: DateTime(2026, 11, 20, 13),
      until: DateTime(2026, 11, 20, 15),
    );

    expect(report.toJson(), {
      'since': DateTime(2026, 11, 20, 13).toUtc().toIso8601String(),
      'until': DateTime(2026, 11, 20, 15).toUtc().toIso8601String(),
      'rows': [
        {
          'kind': 'task',
          'id': 'task',
          'title': 'Task',
          'projectId': 'acme',
          'status': 'review',
          'createdAt': local.toUtc().toIso8601String(),
          'interventions': 0,
          'durationMs': null,
          'tokens': null,
          'usd': null,
        },
      ],
      'totals': {
        'runs': 1,
        'interventions': {'sum': 0, 'counted': 1, 'excluded': 0},
        'duration': {'sumMs': 0, 'meanMs': null, 'counted': 0, 'excluded': 1},
        'tokens': {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0, 'counted': 0, 'excluded': 1},
        'usd': {'state': 'not_reported', 'estimate': null, 'notReported': 0},
      },
    });
    expect((report.toJson()['since'] as String).endsWith('Z'), isTrue);
  });

  test('an unset range covers the 30 days to now, and an unset since the 30 days before until', () {
    final now = DateTime.utc(2026, 11, 26, 12);
    expect(const RunMetricsFilter().rangeAt(now), (since: now.subtract(const Duration(days: 30)), until: now));
    final until = DateTime.utc(2026, 11, 1);
    expect(RunMetricsFilter(until: until).rangeAt(now), (
      since: until.subtract(const Duration(days: 30)),
      until: until,
    ));
  });

  test('each kind parses from its wire name only', () {
    expect([
      for (final name in ['task', 'workflow', 'prompt_job']) RunMetricsKind.tryParse(name),
    ], RunMetricsKind.values);
    expect(RunMetricsKind.tryParse('promptJob'), isNull);
    expect(RunMetricsKind.tryParse('boss'), isNull);
  });
}
