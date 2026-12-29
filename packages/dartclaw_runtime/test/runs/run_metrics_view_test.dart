import 'package:dartclaw_runtime/src/observability/run_metrics.dart';
import 'package:dartclaw_runtime/src/runs/run_metrics_view.dart';
import 'package:test/test.dart';

import 'run_metrics_report_fixtures.dart';

void main() {
  group('parsing', () {
    final now = DateTime(2026, 11, 20, 12);
    const projectIds = {'cookbook', 'website'};
    RunMetricsRequest parse(Map<String, String> params) =>
        parseRunMetricsRequest(params, now: now, projectIds: projectIds);

    test('S05 each range, project and kind reaches the filter, and unknown values take the defaults', () {
      final last30 = (DateTime(2026, 10, 21, 12), now);
      final cases = <(Map<String, String>, (DateTime, DateTime), String?, RunMetricsKind?, RunMetricsRange)>[
        (const {}, last30, null, null, .last30),
        (const {'range': '7'}, (DateTime(2026, 11, 13, 12), now), null, null, .last7),
        (const {'range': '90'}, (DateTime(2026, 8, 22, 12), now), null, null, .last90),
        (
          const {'range': 'custom', 'from': '2026-11-01', 'to': '2026-11-14'},
          (DateTime(2026, 11, 1), DateTime(2026, 11, 15).subtract(const Duration(microseconds: 1))),
          null,
          null,
          .custom,
        ),
        (const {'range': 'custom'}, last30, null, null, .custom),
        (const {'project': 'website', 'kind': 'workflow'}, last30, 'website', .workflow, .last30),
        (const {'range': 'bogus', 'project': 'nope', 'kind': 'boss'}, last30, null, null, .last30),
      ];
      for (final (params, (since, until), projectId, kind, range) in cases) {
        final request = parse(params);
        final filter = request.filter!;
        expect(filter.since!.isAtSameMomentAs(since), isTrue, reason: '$params since ${filter.since}');
        expect(filter.until!.isAtSameMomentAs(until), isTrue, reason: '$params until ${filter.until}');
        expect((filter.projectId, filter.kind, request.range), (projectId, kind, range), reason: '$params');
        expect(request.refusal, isNull, reason: '$params');
      }
    });

    test('S05 a custom range prefills From and To with the last 30 days and keeps the To day whole', () {
      final prefilled = parse(const {'range': 'custom'});
      expect((prefilled.from, prefilled.to), ('2026-10-21', '2026-11-20'));

      final custom = parse(const {'range': 'custom', 'from': '2026-11-01', 'to': '2026-11-14'});
      expect((custom.from, custom.to), ('2026-11-01', '2026-11-14'));
      final until = custom.filter!.until!;
      expect(until.isBefore(DateTime(2026, 11, 14, 23, 59, 59)), isFalse);
      expect(until.isBefore(DateTime(2026, 11, 15)), isTrue);

      final preset = parse(const {'range': '7', 'from': '2026-11-01'});
      expect((preset.from, preset.to), (null, null));
    });

    test('S06 an unparsable or reversed custom range is refused naming From, keeping the submitted dates', () {
      for (final params in const [
        {'range': 'custom', 'from': '2026-13-01', 'to': '2026-11-14'},
        {'range': 'custom', 'from': '2026-11-15', 'to': '2026-11-14'},
      ]) {
        final request = parse(params);
        expect(request.filter, isNull, reason: '$params');
        expect(request.refusal?.field, 'from', reason: '$params');
        expect(request.refusal?.message, startsWith('From '), reason: '$params');
        expect((request.from, request.to), (params['from'], params['to']));
      }
      expect(parse(const {'range': 'custom', 'from': '2026-11-01', 'to': '2026-02-30'}).refusal?.field, 'to');
    });

    test('page=0 and page=x read as page 1', () {
      expect(parse(const {'page': '0'}).page, 1);
      expect(parse(const {'page': 'x'}).page, 1);
      expect(parse(const {'page': '3'}).page, 3);
    });

    test('hrefs leave defaults out and carry From and To only for a custom range', () {
      expect(runMetricsHref(), '/runs/metrics');
      expect(
        runMetricsPageHref(parse(const {'range': '90', 'kind': 'task', 'project': 'website'}), 2),
        '/runs/metrics?range=90&project=website&kind=task&page=2',
      );
      expect(
        runMetricsPageHref(parse(const {'range': 'custom', 'from': '2026-11-01', 'to': '2026-11-14'}), 1),
        '/runs/metrics?range=custom&from=2026-11-01&to=2026-11-14',
      );
    });
  });

  group('view', () {
    test('S02 each card carries its total, per-run figure, extra lines, definitions and excluded runs', () {
      final cards = runMetricsView(fiveRowReport(), projects: fixtureProjects).cards;
      expect(
        [for (final card in cards) (card.label, card.value, card.perRun, card.lines.join(' | '), card.excluded)],
        [
          ('Human interventions', '6', '1.5 per run', '', '1 excluded: 1 scheduled'),
          ('Start → accepted', '16m', '8m per run', '', '3 excluded: 1 in review, 1 running, 1 scheduled'),
          (
            'Tokens',
            '3.4M',
            '856.5K per run',
            'in 2.4M · out 276.0K · cache 796.0K | Estimated USD: \$5.76 (partial: 1 run not reported)',
            '1 excluded: 1 no turns',
          ),
        ],
      );
      expect(
        [for (final card in cards) card.definitions],
        [
          [(label: null, text: runMetricDefinitions['Human interventions'])],
          [(label: null, text: runMetricDefinitions['Start → accepted'])],
          [
            (label: null, text: runMetricDefinitions['Tokens']),
            (label: 'Estimated USD', text: runMetricDefinitions['Estimated USD']),
          ],
        ],
      );
    });

    test('S03 rows read their values, n/a reasons, USD states, links and projects', () {
      final view = runMetricsView(fiveRowReport(), projects: fixtureProjects);
      expect(
        [
          for (final row in view.rows)
            [
              row.kindLabel,
              row.title,
              row.href,
              row.started,
              row.project,
              row.interventions.text,
              row.time.text,
              row.tokens.text,
              row.usd.text,
            ],
        ],
        [
          [
            'Workflow run',
            'implement-plan',
            '/workflows/run-plan',
            'Started 19 Nov 2026',
            'Cookbook',
            '3',
            'n/a (running)',
            '1.9M / 210.0K / 640.0K',
            '\$4.10 partial',
          ],
          [
            'Task',
            'Add retry to webhook sender',
            '/tasks/task-retry',
            'Started 18 Nov 2026',
            'Website',
            '2',
            'n/a (in review)',
            '310.0K / 42.0K / 95.0K',
            '\$1.05',
          ],
          [
            'Task',
            'Draft release notes',
            '/tasks/task-notes',
            'Started 14 Nov 2026',
            'Cookbook',
            '1',
            '7m',
            'n/a (no turns)',
            'n/a',
          ],
          [
            'Scheduled run',
            'heartbeat',
            '/scheduling',
            'Started 10 Nov 2026',
            null,
            'n/a',
            'n/a',
            '4.0K / 2.0K / 0',
            'not reported',
          ],
          [
            'Workflow run',
            'code-review',
            '/workflows/run-review',
            'Started 7 Nov 2026',
            'Website',
            '0',
            '9m',
            '140.0K / 22.0K / 61.0K',
            '\$0.61',
          ],
        ],
      );
      expect([for (final row in view.rows) row.time.absent], [true, true, false, true, false]);
      expect(view.totals, (
        runs: 'Totals · 5 runs',
        interventions: '6 (1 excluded)',
        time: '16m (3 excluded)',
        tokens: '2.4M / 276.0K / 796.0K (1 excluded)',
        usd: '\$5.76 partial',
      ));
      expect(view.countLabel, '5 runs · 21 Oct – 20 Nov 2026');
    });

    test('a project falls back to its id, the local project reads as none, and other n/a reasons name the status', () {
      RunMetricsRow row(String kind, String status, {String? projectId, Duration? duration}) => RunMetricsRow(
        kind: RunMetricsKind.tryParse(kind)!,
        id: 'x',
        title: 'x',
        projectId: projectId,
        status: status,
        createdAt: DateTime(2026, 11, 19),
        interventions: kind == 'prompt_job' ? null : 0,
        duration: duration,
        tokens: null,
        usd: null,
      );
      final report = RunMetricsReport(
        since: DateTime(2025, 12, 1),
        until: DateTime(2026, 1, 5),
        rows: [
          row('task', 'accepted', projectId: 'unregistered'),
          row('workflow', 'awaitingApproval', projectId: '_local'),
          row('prompt_job', 'running'),
        ],
        totals: emptyReport().totals,
      );
      final view = runMetricsView(report, projects: fixtureProjects);
      expect(
        [for (final row in view.rows) (row.project, row.time.text, row.tokens.text)],
        [
          ('unregistered', 'n/a (no start recorded)', 'n/a (no turns)'),
          (null, 'n/a (awaiting approval)', 'n/a (no turns)'),
          (null, 'n/a', 'n/a (running)'),
        ],
      );
      expect(view.countLabel, '0 runs · 1 Dec 2025 – 5 Jan 2026');
    });

    test('S04 a report with no reported cost reads "not reported" everywhere and never \$0.00', () {
      final view = runMetricsView(noCostReport());
      expect([for (final row in view.rows) row.usd.text], ['not reported', 'not reported', 'not reported']);
      expect(view.totals.usd, 'not reported');
      expect(view.cards.last.lines.last, 'Estimated USD: not reported');
    });

    test('S07 one page of 25 rows, the last page clamped, and the same cards and totals on every page', () {
      final report = taskReport(60);
      final first = runMetricsView(report, page: 1);
      final third = runMetricsView(report, page: 3);
      final beyond = runMetricsView(report, page: 9);
      expect([for (final row in first.rows) row.title], [for (var i = 1; i <= 25; i++) 'Task $i']);
      expect([for (final row in third.rows) row.title], [for (var i = 51; i <= 60; i++) 'Task $i']);
      expect((first.page, first.pageCount, third.page, beyond.page), (1, 3, 3, 3));
      expect([for (final row in beyond.rows) row.title], [for (final row in third.rows) row.title]);
      for (final view in [first, third, beyond]) {
        expect(view.totals, first.totals);
        expect(view.totals.runs, 'Totals · 60 runs');
        expect([for (final card in view.cards) card.value], ['60', '2h 0m', '60.0K']);
        expect([for (final card in view.cards) card.excluded], [null, null, null]);
      }
      expect(runMetricsView(taskReport(10)).pageCount, 1);
    });

    test('an empty report counts no runs and reads n/a rather than a zero', () {
      final view = runMetricsView(emptyReport());
      expect(view.rows, isEmpty);
      expect(view.countLabel, '0 runs · 21 Oct – 20 Nov 2026');
      expect([for (final card in view.cards) (card.value, card.perRun)], [('n/a', null), ('n/a', null), ('n/a', null)]);
      expect(view.totals.usd, 'n/a');
    });
  });
}
