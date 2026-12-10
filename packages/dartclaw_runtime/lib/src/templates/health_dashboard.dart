import '../audit/audit_log_reader.dart';
import '../health/health_service.dart';
import 'audit_table.dart';
import 'components.dart';
import 'helpers.dart';
import 'layout.dart';
import 'loader.dart';
import 'sidebar.dart';
import 'topbar.dart';

/// Renders the full health dashboard page.
String healthDashboardTemplate({
  required String status,
  required int uptimeSeconds,
  required String workerState,
  required int sessionCount,
  required int totalArtifactDiskBytes,
  required String version,
  required SidebarData sidebarData,
  required List<NavItem> navItems,
  AuditPage? auditPage,
  String? verdictFilter,
  String? guardFilter,
  String restartBannerHtml = '',
  String appName = 'DartClaw',
  Map<String, dynamic>? pubsubHealth,
  Map<String, dynamic>? contentGuardHealth,
}) {
  final uptimeStr = formatUptime(uptimeSeconds);
  final artifactDiskStr = formatBytes(totalArtifactDiskBytes);
  final statusLabel = titleCase(status);

  final statusVariant = healthStatusBadgeVariant(status);
  final statusBadgeClass = 'status-badge-$statusVariant';
  // Card and dot styling hangs off the badge variant rather than off the status
  // word, so this view reads no health vocabulary of its own.
  final (statusCardClass, statusDotClass) = switch (statusVariant) {
    'success' => ('card-featured-accent', 'status-dot--live'),
    'warning' => ('card-featured-warning', 'status-dot--warning'),
    _ => ('card-featured-error', 'status-dot--error'),
  };

  // Status is never carried by the hero copy alone — the badge card below
  // remains the semantic signal; this is the view's brand moment.
  final heroHtml = promptHeroTemplate(
    eyebrow: 'System health',
    titleHtml: switch (status) {
      'healthy' => 'All systems <span class="text-gradient">luminous</span>',
      'degraded' => 'Running degraded',
      _ => 'Attention needed',
    },
  );

  final workerValueClass = switch (workerState) {
    '' => 'value-absent',
    'idle' => 'text-success',
    'crashed' => 'text-error',
    _ => 'text-muted',
  };

  final sidebar = buildSidebar(sidebarData: sidebarData, navItems: navItems, appName: appName);

  final topbar = pageTopbarTemplate(title: 'System Health', restartBannerHtml: restartBannerHtml);

  // Uptime and session count live in the KPI row above; the service cards carry
  // only the facts that row cannot express.
  final cardDefs = <Map<String, dynamic>>[
    {
      'title': 'Storage',
      'variant': 'success',
      'badgeText': 'ok',
      'rows': <Map<String, dynamic>>[
        {'label': 'Database', 'value': 'PostgreSQL', 'valueClass': ''},
        {'label': 'Sessions', 'value': 'NDJSON files', 'valueClass': ''},
      ],
    },
  ];

  if (pubsubHealth != null) {
    final pubsubStatus = pubsubHealth['status'] as String? ?? 'disabled';
    final pubsubEnabled = pubsubHealth['enabled'] as bool? ?? false;
    final lastPull = pubsubHealth['last_successful_pull'] as String?;
    final errors = pubsubHealth['consecutive_errors'] as int? ?? 0;
    final activeSubs = pubsubHealth['active_subscriptions'] as int? ?? 0;

    final pubsubVariant = switch (pubsubStatus) {
      'healthy' => 'success',
      'degraded' => 'warning',
      'unavailable' => 'error',
      _ => 'muted',
    };
    final pubsubBadgeText = switch (pubsubStatus) {
      'disabled' => 'off',
      _ => pubsubStatus,
    };

    final lastPullDisplay = lastPull == null ? 'never' : formatRelativeTimeIso(lastPull);

    final pubsubRows = <Map<String, dynamic>>[
      {
        'label': 'Status',
        'value': pubsubEnabled ? pubsubStatus : 'Not configured',
        'valueClass': switch (pubsubStatus) {
          'healthy' => 'text-success',
          'degraded' => 'text-warning',
          'unavailable' || 'disabled' => 'text-muted',
          _ => '',
        },
      },
      {'label': 'Last Pull', 'value': lastPullDisplay, 'valueClass': lastPullDisplay.isEmpty ? 'value-absent' : ''},
      {'label': 'Subscriptions', 'value': '$activeSubs active', 'valueClass': ''},
      if (errors > 0) {'label': 'Errors', 'value': '$errors consecutive', 'valueClass': 'text-warning'},
    ];

    cardDefs.add({'title': 'Pub/Sub', 'variant': pubsubVariant, 'badgeText': pubsubBadgeText, 'rows': pubsubRows});
  }

  if (contentGuardHealth != null) cardDefs.add(_contentGuardCard(contentGuardHealth));

  final cardsHtml = cardDefs
      .map(
        (c) => infoCardTemplate(
          title: c['title'] as String,
          badgeText: c['badgeText'] as String,
          variant: c['variant'] as String,
          rows: (c['rows'] as List).cast<Map<String, dynamic>>(),
        ),
      )
      .join('\n');

  final metricsHtml = [
    metricCardTemplate(color: 'accent', value: uptimeStr, label: 'Uptime'),
    metricCardTemplate(color: 'info', value: '$sessionCount', label: 'Sessions'),
    metricCardTemplate(color: 'info', value: artifactDiskStr, label: 'Task Artifacts'),
  ].join('\n');

  final auditSection = auditTableFragment(
    auditPage: auditPage ?? AuditPage.empty,
    verdictFilter: verdictFilter,
    guardFilter: guardFilter,
  );

  final body = templateLoader.trellis.render(templateLoader.source('health_dashboard'), {
    'sidebar': sidebar,
    'topbar': topbar,
    'statusCardClass': statusCardClass,
    'statusBadgeClass': statusBadgeClass,
    'statusDotClass': statusDotClass,
    'heroHtml': heroHtml,
    'statusLabel': statusLabel,
    'version': version,
    'workerState': workerState,
    'workerValueClass': workerValueClass,
    'cardsHtml': cardsHtml,
    'metricsHtml': metricsHtml,
    'auditSection': auditSection,
  });

  return layoutTemplate(title: 'Health', body: body, appName: appName, scripts: standardShellScripts());
}

/// The Content Guard card over the `/health` `content_guard` row.
///
/// Failing takes the error variant because every failure raises a critical
/// alert; an absent time is `never`, as on the Pub/Sub card.
Map<String, dynamic> _contentGuardCard(Map<String, dynamic> row) {
  final provider = row['provider'] as String? ?? '';
  final lastPass = row['last_pass_at'] as String?;
  final lastFailure = row['last_failure_at'] as String?;
  final failures = row['consecutive_failures'] as int? ?? 0;
  final reason = row['last_failure_reason'] as String?;
  String relativeOrNever(String? iso) => iso == null ? 'never' : formatRelativeTimeIso(iso);

  final (variant, badgeText) = switch ((failures, lastPass)) {
    (> 0, _) => ('error', 'failing'),
    (_, final _?) => ('success', 'ok'),
    _ => ('muted', 'no classifications yet'),
  };

  return {
    'title': 'Content Guard',
    'variant': variant,
    'badgeText': badgeText,
    'rows': <Map<String, dynamic>>[
      {'label': 'Provider', 'value': provider, 'valueClass': ''},
      {'label': 'Last Pass', 'value': relativeOrNever(lastPass), 'valueClass': ''},
      {'label': 'Last Failure', 'value': relativeOrNever(lastFailure), 'valueClass': ''},
      {'label': 'Consecutive Failures', 'value': '$failures', 'valueClass': failures > 0 ? 'text-error' : ''},
      {'label': 'Last Reason', 'value': reason ?? 'none', 'valueClass': reason == null ? 'value-absent' : ''},
    ],
  };
}
