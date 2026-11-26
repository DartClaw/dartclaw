import 'package:dartclaw_core/dartclaw_core.dart' show PromptJobRunRepository;
import 'package:shelf/shelf.dart';

import '../../runs/runs_list_query.dart';
import '../../templates/runs.dart';
import '../dashboard_page.dart';
import '../web_utils.dart';

/// The runs list at `/runs`: tasks, workflow runs and scheduled prompt-job runs in one server-paged list.
///
/// Query parameters: `status` (`running`, `waiting`, `failed` or `completed`; anything else lists every row),
/// `background=1`, and the 1-based `page`, clamped to the last page.
class RunsPage extends DashboardPage {
  /// [showTasks] alone decides whether the page offers New task.
  new({PromptJobRunRepository? promptJobRuns, required bool showTasks})
    : _promptJobRuns = promptJobRuns,
      _showTasks = showTasks;

  final PromptJobRunRepository? _promptJobRuns;
  final bool _showTasks;

  @override
  String get route => '/runs';

  @override
  String get title => 'Runs';

  @override
  String? get icon => 'play';

  @override
  String get navGroup => 'work';

  @override
  Future<Response> handler(Request request, PageContext context) async {
    final params = request.url.queryParameters;
    final status = {for (final MapEntry(:key, :value) in runsStatusParams.entries) value: key}[params['status']];
    final background = params['background'] == '1';
    final requestedPage = int.tryParse(params['page'] ?? '') ?? 1;

    final page = await RunsListQuery(
      tasks: context.taskService,
      workflows: context.workflowService,
      promptJobRuns: _promptJobRuns,
      projects: context.projectService,
      taskEvents: context.taskEventService,
    ).page(status: status, background: background, page: requestedPage);
    final actions = (newTask: _showTasks, runWorkflow: context.workflowService != null);

    if (_wantsRunsContent(request)) {
      return Response.ok(
        runsContentFragment(page: page, status: status, background: background, actions: actions),
        headers: htmlHeaders,
      );
    }
    return Response.ok(
      runsPageTemplate(
        sidebarData: await context.sidebar.build(),
        navItems: context.navItems(activePage: title),
        page: page,
        status: status,
        background: background,
        actions: actions,
        restartBannerHtml: context.restartBannerHtml(),
        appName: context.appName,
      ),
      headers: htmlHeaders,
    );
  }

  /// A request swapping `#runs-content` itself gets that fragment alone. A sidebar navigation is an HTMX request
  /// too, but it targets `#main-content` and selects from the full page, so it keys on the target, not the header.
  static bool _wantsRunsContent(Request request) =>
      wantsFragment(request) && (request.headers['HX-Target']?.endsWith('#runs-content') ?? false);
}
