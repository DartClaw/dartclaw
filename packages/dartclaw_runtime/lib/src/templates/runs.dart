import 'package:dartclaw_core/dartclaw_core.dart' show TaskStatus;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;

import '../runs/run_status_bucket.dart';
import '../runs/runs_list_query.dart';
import 'components.dart';
import 'helpers.dart';
import 'layout.dart';
import 'loader.dart';
import 'scheduling.dart' show dreamingMetrics, dreamingOutcome;
import 'sidebar.dart';
import 'topbar.dart';

/// The `status` query value of each bucket on `/runs`.
const runsStatusParams = <RunStatusBucket, String>{
  RunStatusBucket.running: 'running',
  RunStatusBucket.waitingOnYou: 'waiting',
  RunStatusBucket.failed: 'failed',
  RunStatusBucket.completed: 'completed',
};

/// The `/runs` URL for [status], [background] and [page]; a default value is left out.
String runsHref({RunStatusBucket? status, bool background = false, int page = 1}) {
  final query = Uri(
    queryParameters: {
      'status': ?runsStatusParams[status],
      if (background) 'background': '1',
      if (page > 1) 'page': '$page',
    },
  ).query;
  return query.isEmpty ? '/runs' : '/runs?$query';
}

/// What the page around the list offers: the New task dialog and the Workflows page.
typedef RunsPageActions = ({bool newTask, bool runWorkflow});

/// A view of the Runs page, each a tab of its bar.
enum RunsTab {
  list('List', '/runs'),
  metrics('Metrics', '/runs/metrics');

  final String label;
  final String href;

  new(this.label, this.href);
}

const _newTaskButton =
    '<button class="btn btn-primary" type="button" hx-get="/tasks/new" '
    'hx-target="#new-task-dialog-host" hx-swap="innerHTML" data-icon="plus">New task</button>';
const _runWorkflowLink =
    '<a class="btn btn-secondary" href="/workflows" hx-get="/workflows" hx-target="#main-content" '
    'hx-select="#main-content" hx-swap="outerHTML" hx-push-url="true" '
    'hx-select-oob="#topbar,#restart-banner-slot,#sidebar">Run workflow</a>';

/// The head both Runs pages share: their header [actions], then the tab bar marking [activeTab], or no bar when
/// [activeTab] is `null`.
String runsHeadFragment({required RunsPageActions actions, required RunsTab? activeTab}) {
  final headerActions = [if (actions.newTask) _newTaskButton, if (actions.runWorkflow) _runWorkflowLink].join();
  return templateLoader.trellis.renderFragment(
    templateLoader.source('runs'),
    fragment: 'runsHead',
    context: {
      'pageHeaderHtml': headerActions.isEmpty ? null : pageHeaderTemplate(actionsHtml: headerActions),
      'tabs': activeTab == null
          ? null
          : [
              for (final tab in RunsTab.values)
                {'label': tab.label, 'href': tab.href, 'current': tab == activeTab ? 'page' : null},
            ],
    },
  );
}

/// The full runs page, shell included; [status] waiting marks Waiting on you, not Runs, in the Work group.
String runsPageTemplate({
  required SidebarData sidebarData,
  required List<NavItem> navItems,
  required RunsListPage page,
  required RunStatusBucket? status,
  required bool background,
  required RunsPageActions actions,
  bool metricsTab = false,
  String restartBannerHtml = '',
  String appName = 'DartClaw',
}) {
  final body = templateLoader.trellis.renderFragment(
    templateLoader.source('runs'),
    fragment: 'runs',
    context: {
      'sidebar': buildSidebar(
        sidebarData: sidebarData,
        navItems: navItems,
        waitingActive: status == RunStatusBucket.waitingOnYou,
        appName: appName,
      ),
      'topbar': pageTopbarTemplate(title: 'Runs', restartBannerHtml: restartBannerHtml),
      'contentHtml': runsContentFragment(
        page: page,
        status: status,
        background: background,
        actions: actions,
        metricsTab: metricsTab,
      ),
    },
  );
  return layoutTemplate(title: 'Runs', body: body, appName: appName, scripts: standardShellScripts());
}

/// The `#runs-content` fragment a filter, toggle, pager or live refresh swaps; [metricsTab] adds the tab bar.
String runsContentFragment({
  required RunsListPage page,
  required RunStatusBucket? status,
  required bool background,
  required RunsPageActions actions,
  bool metricsTab = false,
}) {
  return templateLoader.trellis.renderFragment(
    templateLoader.source('runs'),
    fragment: 'runsContent',
    context: {
      'headHtml': runsHeadFragment(actions: actions, activeTab: metricsTab ? .list : null),
      'hasAnyRecord': page.hasAnyRecord,
      'emptyStateHtml': emptyStateTemplate(
        title: 'No runs yet',
        body: 'Tasks, workflow runs and scheduled runs show up here.',
        actionHtml: actions.newTask ? _newTaskButton : (actions.runWorkflow ? _runWorkflowLink : null),
      ),
      'chips': [
        for (final bucket in [null, ...RunStatusBucket.values])
          {
            'label': bucket == null ? 'All' : _bucketLabel(bucket),
            'count': bucket == RunStatusBucket.waitingOnYou ? page.waitingCount : null,
            'pressed': bucket == status,
            'href': runsHref(status: bucket, background: background, page: page.page),
          },
      ],
      'background': background,
      'backgroundHref': runsHref(status: status, background: !background, page: page.page),
      'countLabel': _countLabel(page),
      'tableRows': _tableRows(page, status),
      'noMatch': page.rows.isEmpty ? _noMatch(status, background) : null,
      'pager': page.pageCount > 1
          ? {
              'label': 'Page ${page.page} of ${page.pageCount}',
              'previousHref': page.page > 1
                  ? runsHref(status: status, background: background, page: page.page - 1)
                  : null,
              'nextHref': page.page < page.pageCount
                  ? runsHref(status: status, background: background, page: page.page + 1)
                  : null,
            }
          : null,
    },
  );
}

String _bucketLabel(RunStatusBucket bucket) => switch (bucket) {
  RunStatusBucket.running => 'Running',
  RunStatusBucket.waitingOnYou => 'Waiting on you',
  RunStatusBucket.failed => 'Failed',
  RunStatusBucket.completed => 'Completed',
};

String _countLabel(RunsListPage page) {
  final noun = page.total == 1 ? 'run' : 'runs';
  return page.pageCount > 1 ? '${page.rows.length} of ${page.total} $noun' : '${page.total} $noun';
}

/// The page's rows under their group headers: waiting rows, then the rest, or one group named for the filter.
List<Map<String, Object?>> _tableRows(RunsListPage page, RunStatusBucket? status) {
  final waitingLabel = 'Waiting on you · ${page.waitingCount}';
  final rows = <Map<String, Object?>>[];
  String? currentGroup;
  for (final row in page.rows) {
    final group = switch (status) {
      null => row.bucket == RunStatusBucket.waitingOnYou ? waitingLabel : 'All runs',
      RunStatusBucket.waitingOnYou => waitingLabel,
      final bucket => _bucketLabel(bucket),
    };
    if (group != currentGroup) {
      rows.add({'isGroup': true, 'label': group});
      currentGroup = group;
    }
    rows.add(_rowView(row));
  }
  return rows;
}

Map<String, Object?> _noMatch(RunStatusBucket? status, bool background) {
  if (status == null) {
    // With no filter, an empty page and existing records mean every record is a hidden background one.
    return {
      'message': 'Only background runs so far.',
      'action': 'Show background runs',
      'href': runsHref(background: true),
    };
  }
  return {
    'message': switch (status) {
      RunStatusBucket.running => 'Nothing is running.',
      RunStatusBucket.waitingOnYou => 'Nothing is waiting on you.',
      RunStatusBucket.failed => 'No failed runs.',
      RunStatusBucket.completed => 'No completed runs.',
    },
    'action': 'Clear filter',
    'href': runsHref(background: background),
  };
}

Map<String, Object?> _rowView(RunsListRow row) {
  final starter = absentValue(row.starter);
  final duration = row.duration;
  return {
    'isGroup': false,
    'dot': switch (row.bucket) {
      RunStatusBucket.running => 'live',
      RunStatusBucket.waitingOnYou => 'attention',
      RunStatusBucket.failed => 'error',
      RunStatusBucket.completed => 'success',
      null => 'idle',
    },
    'statusLabel': _statusLabel(row),
    'kindLabel': switch (row.kind) {
      RunKind.task => 'Task',
      RunKind.workflowRun => 'Workflow run',
      RunKind.scheduledRun => 'Scheduled run',
    },
    'background': row.background,
    'href': row.href,
    'title': row.title,
    'subParts': _subParts(row),
    'originLabel': runOriginLabels[row.origin.surface] ?? 'Unknown',
    'starter': starter.value,
    'starterAbsent': starter.isAbsent,
    'startedLabel': formatRelativeTime(row.startedAt),
    'startedIso': row.startedAt.toUtc().toIso8601String(),
    'durationLabel': duration == null ? null : '${formatRunDuration(duration)}${row.ongoing ? ' so far' : ''}',
    'durationAbsent': duration == null,
  };
}

/// The badge text of each origin surface the runs list names; any other surface reads Unknown.
const runOriginLabels = <String, String>{
  'slack': 'Slack',
  'googlechat': 'Google Chat',
  'whatsapp': 'WhatsApp',
  'signal': 'Signal',
  'web': 'Web',
  'cron': 'Schedule',
  'mcp': 'MCP',
  'cli': 'CLI',
  'api': 'API',
  'github': 'GitHub',
};

/// A bucketed row reads its bucket, so queued and pending read Running (the list shows no queue state), except that a
/// waiting row names how it waits; an unbucketed row reads its own status.
String _statusLabel(RunsListRow row) => row.dreamingRun == null
    ? switch ((row.bucket, row.status)) {
        (RunStatusBucket.waitingOnYou, TaskStatus.review) => 'Review',
        (RunStatusBucket.waitingOnYou, WorkflowRunStatus.awaitingApproval) => 'Awaiting approval',
        (RunStatusBucket.waitingOnYou, final status) => titleCase(status.name),
        (final RunStatusBucket bucket, _) => _bucketLabel(bucket),
        (null, final status) => titleCase(status.name),
      }
    : dreamingOutcome(row.dreamingRun!);

List<Map<String, Object?>>? _subParts(RunsListRow row) {
  final progress = row.stepProgress;
  final texts = <({String text, bool code})>[
    if (row.projectName case final project?) (text: project, code: false),
    if (row.parentTitle case final parent?) (text: 'child of "$parent"', code: false),
    if (row.kind == RunKind.workflowRun) (text: row.title, code: false),
    if (row.approvalStepId case final step?) (text: 'step "$step"', code: false),
    if (progress != null) (text: 'step ${progress.current} of ${progress.total}', code: false),
    if (row.dreamingRun case final fire?)
      for (final metric in dreamingMetrics(fire)) (text: metric, code: false)
    else if (row.kind == RunKind.scheduledRun)
      (text: row.title, code: true),
    if (row.undelivered) (text: 'not delivered', code: false),
  ];
  if (texts.isEmpty) return null;
  return [
    for (final (index, part) in texts.indexed) {'text': part.text, 'code': part.code, 'separator': index > 0},
  ];
}
