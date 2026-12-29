import 'package:dartclaw_runtime/src/observability/run_metrics.dart';

/// The project names the page scenarios read.
const fixtureProjects = {'cookbook': 'Cookbook', 'website': 'Website'};

/// The five-row report: 21 Oct to 20 Nov 2026, newest first, one row per n/a and USD case.
RunMetricsReport fiveRowReport() => RunMetricsReport(
  since: DateTime(2026, 10, 21, 12),
  until: DateTime(2026, 11, 20, 12),
  rows: [
    RunMetricsRow(
      kind: .workflow,
      id: 'run-plan',
      title: 'implement-plan',
      projectId: 'cookbook',
      status: 'running',
      createdAt: DateTime(2026, 11, 19, 9),
      interventions: 3,
      duration: null,
      tokens: (input: 1900000, output: 210000, cacheRead: 600000, cacheWrite: 40000),
      usd: (state: .partial, estimate: 4.10),
    ),
    RunMetricsRow(
      kind: .task,
      id: 'task-retry',
      title: 'Add retry to webhook sender',
      projectId: 'website',
      status: 'review',
      createdAt: DateTime(2026, 11, 18, 9),
      interventions: 2,
      duration: null,
      tokens: (input: 310000, output: 42000, cacheRead: 95000, cacheWrite: 0),
      usd: (state: .reported, estimate: 1.05),
    ),
    RunMetricsRow(
      kind: .task,
      id: 'task-notes',
      title: 'Draft release notes',
      projectId: 'cookbook',
      status: 'accepted',
      createdAt: DateTime(2026, 11, 14, 9),
      interventions: 1,
      duration: const Duration(minutes: 7),
      tokens: null,
      usd: null,
    ),
    RunMetricsRow(
      kind: .promptJob,
      id: 'fire-heartbeat',
      title: 'heartbeat',
      projectId: null,
      status: 'completed',
      createdAt: DateTime(2026, 11, 10, 9),
      interventions: null,
      duration: null,
      tokens: (input: 4000, output: 2000, cacheRead: 0, cacheWrite: 0),
      usd: (state: .notReported, estimate: null),
    ),
    RunMetricsRow(
      kind: .workflow,
      id: 'run-review',
      title: 'code-review',
      projectId: 'website',
      status: 'completed',
      createdAt: DateTime(2026, 11, 7, 9),
      interventions: 0,
      duration: const Duration(minutes: 9),
      tokens: (input: 140000, output: 22000, cacheRead: 61000, cacheWrite: 0),
      usd: (state: .reported, estimate: 0.61),
    ),
  ],
  totals: const RunMetricsTotals(
    runs: 5,
    interventions: (sum: 6, counted: 4, excluded: 1),
    duration: (sum: Duration(minutes: 16), counted: 2, excluded: 3),
    meanDuration: Duration(minutes: 8),
    tokens: (sum: (input: 2354000, output: 276000, cacheRead: 756000, cacheWrite: 40000), counted: 4, excluded: 1),
    usd: (state: .partial, estimate: 5.76),
    usdNotReported: 1,
  ),
);

/// Three rows with tokens whose providers reported no cost.
RunMetricsReport noCostReport() => RunMetricsReport(
  since: DateTime(2026, 10, 21, 12),
  until: DateTime(2026, 11, 20, 12),
  rows: [
    for (final (index, kind) in const [RunMetricsKind.task, RunMetricsKind.workflow, RunMetricsKind.promptJob].indexed)
      RunMetricsRow(
        kind: kind,
        id: 'row-$index',
        title: 'Row $index',
        projectId: null,
        status: 'completed',
        createdAt: DateTime(2026, 11, 19 - index, 9),
        interventions: kind == .promptJob ? null : 0,
        duration: kind == .promptJob ? null : const Duration(minutes: 5),
        tokens: (input: 1000, output: 100, cacheRead: 0, cacheWrite: 0),
        usd: (state: .notReported, estimate: null),
      ),
  ],
  totals: const RunMetricsTotals(
    runs: 3,
    interventions: (sum: 0, counted: 2, excluded: 1),
    duration: (sum: Duration(minutes: 10), counted: 2, excluded: 1),
    meanDuration: Duration(minutes: 5),
    tokens: (sum: (input: 3000, output: 300, cacheRead: 0, cacheWrite: 0), counted: 3, excluded: 0),
    usd: (state: .notReported, estimate: null),
    usdNotReported: 3,
  ),
);

/// [count] accepted tasks, `task-01` newest, with totals over all of them.
RunMetricsReport taskReport(int count) => RunMetricsReport(
  since: DateTime(2026, 8, 22, 12),
  until: DateTime(2026, 11, 20, 12),
  rows: [
    for (var i = 1; i <= count; i++)
      RunMetricsRow(
        kind: .task,
        id: 'task-${i.toString().padLeft(2, '0')}',
        title: 'Task $i',
        projectId: 'website',
        status: 'accepted',
        createdAt: DateTime(2026, 11, 20, 11).subtract(Duration(hours: i)),
        interventions: 1,
        duration: const Duration(minutes: 2),
        tokens: (input: 1000, output: 0, cacheRead: 0, cacheWrite: 0),
        usd: (state: .reported, estimate: 0.01),
      ),
  ],
  totals: RunMetricsTotals(
    runs: count,
    interventions: (sum: count, counted: count, excluded: 0),
    duration: (sum: Duration(minutes: 2 * count), counted: count, excluded: 0),
    meanDuration: const Duration(minutes: 2),
    tokens: (sum: (input: 1000 * count, output: 0, cacheRead: 0, cacheWrite: 0), counted: count, excluded: 0),
    usd: (state: .reported, estimate: 0.01 * count),
    usdNotReported: 0,
  ),
);

/// A report over the default range with no rows.
RunMetricsReport emptyReport() => RunMetricsReport(
  since: DateTime(2026, 10, 21, 12),
  until: DateTime(2026, 11, 20, 12),
  rows: const [],
  totals: const RunMetricsTotals(
    runs: 0,
    interventions: (sum: 0, counted: 0, excluded: 0),
    duration: (sum: Duration.zero, counted: 0, excluded: 0),
    meanDuration: null,
    tokens: (sum: (input: 0, output: 0, cacheRead: 0, cacheWrite: 0), counted: 0, excluded: 0),
    usd: (state: .reported, estimate: 0),
    usdNotReported: 0,
  ),
);
