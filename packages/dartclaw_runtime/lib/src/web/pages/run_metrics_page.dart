import 'package:dartclaw_kernel/dartclaw_kernel.dart' show Project;
import 'package:shelf/shelf.dart';

import '../../observability/run_metrics_query.dart';
import '../../runs/run_metrics_view.dart';
import '../../templates/run_metrics.dart';
import '../dashboard_page.dart';
import '../web_utils.dart';
import 'runs_page.dart';

/// The Metrics tab of Runs at `/runs/metrics`: per-run interventions, time, tokens and estimated USD with their
/// totals, over one range, project and kind.
///
/// Query parameters are those [parseRunMetricsRequest] reads. A refused custom range answers 400 without querying.
/// Each request runs [RunMetricsQuery.run] once and pages its report in memory.
class RunMetricsPage extends DashboardPage implements DashboardNavigationExclusion {
  /// [showTasks] decides whether the page offers New task, as on the List tab.
  new({required RunMetricsQuery query, required bool showTasks, DateTime Function() now = DateTime.now})
    : _query = query,
      _showTasks = showTasks,
      _now = now;

  final RunMetricsQuery _query;
  final bool _showTasks;
  final DateTime Function() _now;

  @override
  String get route => '/runs/metrics';

  @override
  String get title => 'Metrics';

  @override
  String? get icon => 'tasks';

  @override
  String get navGroup => 'work';

  @override
  Future<Response> handler(Request request, PageContext context) async {
    final projects = <String, String>{
      for (final project in await context.projectService?.getAll() ?? const <Project>[])
        // The implicit local project is no project, as the runs list reads it.
        if (project.id != '_local') project.id: project.name,
    };
    final parsed = parseRunMetricsRequest(request.url.queryParameters, now: _now(), projectIds: projects.keys.toSet());
    final filter = parsed.filter;
    final view = filter == null
        ? null
        : runMetricsView(await _query.run(filter), projects: projects, page: parsed.page);
    final content = runMetricsContentFragment(
      request: parsed,
      view: view,
      actions: (newTask: _showTasks, runWorkflow: context.workflowService != null),
      projects: projects,
    );
    final status = filter == null ? 400 : 200;

    if (wantsFragmentFor(request, 'run-metrics-content')) {
      return Response(status, body: content, headers: htmlHeaders);
    }
    return Response(
      status,
      body: runMetricsPageTemplate(
        sidebarData: await context.sidebar.build(),
        navItems: context.navItems(activePage: RunsPage.navigationTitle),
        contentHtml: content,
        restartBannerHtml: context.restartBannerHtml(),
        appName: context.appName,
      ),
      headers: htmlHeaders,
    );
  }
}
