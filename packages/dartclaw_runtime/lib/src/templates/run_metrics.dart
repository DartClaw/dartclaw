import 'dart:convert';

import '../observability/run_metrics.dart' show RunMetricsKind;
import '../runs/run_metrics_view.dart';
import 'components.dart';
import 'layout.dart';
import 'loader.dart';
import 'runs.dart';
import 'sidebar.dart';
import 'topbar.dart';

/// The full metrics page, shell included.
String runMetricsPageTemplate({
  required SidebarData sidebarData,
  required List<NavItem> navItems,
  required String contentHtml,
  String restartBannerHtml = '',
  String appName = 'DartClaw',
}) {
  final body = templateLoader.trellis.renderFragment(
    templateLoader.source('run_metrics'),
    fragment: 'runMetrics',
    context: {
      'sidebar': buildSidebar(sidebarData: sidebarData, navItems: navItems, appName: appName),
      'topbar': pageTopbarTemplate(title: 'Runs', restartBannerHtml: restartBannerHtml),
      'contentHtml': contentHtml,
    },
  );
  return layoutTemplate(title: 'Run metrics', body: body, appName: appName, scripts: standardShellScripts());
}

/// The `#run-metrics-content` fragment a range chip, select, Apply or pager swaps.
///
/// [view] is `null` exactly when [request] was refused; [projects] maps each project the select offers to its name.
String runMetricsContentFragment({
  required RunMetricsRequest request,
  required RunMetricsView? view,
  required RunsPageActions actions,
  required Map<String, String> projects,
}) {
  final refusal = request.refusal;
  final hasRows = view != null && view.rows.isNotEmpty;
  return templateLoader.trellis.renderFragment(
    templateLoader.source('run_metrics'),
    fragment: 'runMetricsContent',
    context: {
      'headHtml': runsHeadFragment(actions: actions, activeTab: .metrics),
      'rangeChips': [
        for (final range in RunMetricsRange.values)
          {'value': range.param, 'label': range.label, 'pressed': range == request.range},
      ],
      'custom': request.range == .custom
          ? {
              'from': request.from,
              'to': request.to,
              'fromInvalid': refusal?.field == 'from' ? 'true' : null,
              'toInvalid': refusal?.field == 'to' ? 'true' : null,
            }
          : null,
      // The selects re-submit on change with no submit button pressed, so they carry the range themselves.
      'rangeVals': jsonEncode({'range': request.range.param}),
      'projectOptions': [
        {'value': '', 'label': 'All projects', 'selected': request.projectId == null},
        for (final MapEntry(key: id, value: name) in projects.entries)
          {'value': id, 'label': name, 'selected': id == request.projectId},
      ],
      'kindOptions': [
        for (final kind in [null, ...RunMetricsKind.values])
          {'value': kind?.wireName ?? '', 'label': _kindOptionLabel(kind), 'selected': kind == request.kind},
      ],
      'countLabel': view?.countLabel,
      'refusal': refusal?.message,
      'emptyStateHtml': view != null && !hasRows
          ? emptyStateTemplate(
              title: 'No runs in this range',
              body: 'Widen the range or clear the project and kind filters.',
              actionHtml: _widenAction,
            )
          : null,
      'results': hasRows ? _results(request, view) : null,
    },
  );
}

final _widenAction = () {
  final href = runMetricsHref(range: .last90);
  return '<a class="btn btn-primary" href="$href" hx-get="$href" hx-target="#run-metrics-content" '
      'hx-swap="outerHTML" hx-push-url="true">Last 90 days</a>';
}();

String _kindOptionLabel(RunMetricsKind? kind) => switch (kind) {
  null => 'All kinds',
  .task => 'Tasks',
  .workflow => 'Workflow runs',
  .promptJob => 'Scheduled runs',
};

Map<String, Object?> _results(RunMetricsRequest request, RunMetricsView view) => {
  'cards': [
    for (final card in view.cards)
      {
        'label': card.label,
        'value': card.value,
        'perRun': card.perRun,
        'lines': card.lines,
        'definitions': [
          for (final definition in card.definitions) {'label': definition.label, 'text': definition.text},
        ],
        'excluded': card.excluded,
      },
  ],
  'rows': [
    for (final row in view.rows)
      {
        'kindLabel': row.kindLabel,
        'title': row.title,
        'href': row.href,
        'started': row.started,
        'startedIso': row.startedIso,
        'project': row.project,
        'projectAbsent': row.project == null,
        'interventions': row.interventions.text,
        'interventionsAbsent': row.interventions.absent,
        'time': row.time.text,
        'timeAbsent': row.time.absent,
        'tokens': row.tokens.text,
        'tokensAbsent': row.tokens.absent,
        'usd': row.usd.text,
        'usdAbsent': row.usd.absent,
      },
  ],
  'totals': {
    'runs': view.totals.runs,
    'interventions': view.totals.interventions,
    'time': view.totals.time,
    'tokens': view.totals.tokens,
    'usd': view.totals.usd,
  },
  'pager': view.pageCount > 1
      ? {
          'label': 'Page ${view.page} of ${view.pageCount}',
          'previousHref': view.page > 1 ? runMetricsPageHref(request, view.page - 1) : null,
          'nextHref': view.page < view.pageCount ? runMetricsPageHref(request, view.page + 1) : null,
        }
      : null,
};
