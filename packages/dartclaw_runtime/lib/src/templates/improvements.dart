import 'package:dartclaw_core/dartclaw_core.dart';

import '../improvement/improvement_inbox.dart';
import 'components.dart';
import 'helpers.dart';
import 'layout.dart';
import 'loader.dart';
import 'sidebar.dart';
import 'topbar.dart';

/// The inbox's two tabs; `/improvements?tab=resolved` opens Resolved, any other value Needs review.
enum ImprovementsTab { needsReview, resolved }

/// How a proposal card renders: plain, with the Mark as filed form open, or with the dismiss confirmation.
enum ProposalCardMode { plain, filed, dismiss }

/// A Mark as filed form re-rendered open for proposal [id], holding the operator's [value] and its [error].
typedef FiledFormEntry = ({String id, String value, String? error});

/// The tab's URL, which a tab link pushes.
String improvementsHref(ImprovementsTab tab) =>
    tab == ImprovementsTab.resolved ? '/improvements?tab=resolved' : '/improvements';

/// The full inbox page, shell included.
String improvementsPageTemplate({
  required SidebarData sidebarData,
  required List<NavItem> navItems,
  required ImprovementInboxSnapshot snapshot,
  required ImprovementsTab tab,
  String restartBannerHtml = '',
  String appName = 'DartClaw',
}) {
  final body = templateLoader.trellis.renderFragment(
    templateLoader.source('improvements'),
    fragment: 'improvements',
    context: {
      'sidebar': buildSidebar(sidebarData: sidebarData, navItems: navItems, appName: appName),
      'topbar': pageTopbarTemplate(title: 'Improvements', restartBannerHtml: restartBannerHtml),
      'contentHtml': improvementsContentFragment(snapshot: snapshot, tab: tab),
    },
  );
  return layoutTemplate(title: 'Improvements', body: body, appName: appName, scripts: standardShellScripts());
}

/// The `#improvements-content` fragment a tab swaps and every action answers.
String improvementsContentFragment({
  required ImprovementInboxSnapshot snapshot,
  required ImprovementsTab tab,
  FiledFormEntry? filedForm,
}) {
  final approved = snapshot.approvedCount;
  final resolved = approved + snapshot.rejectedCount;
  final percent = resolved == 0 ? null : (approved * 100 / resolved).round();
  final items = tab == ImprovementsTab.resolved ? snapshot.resolved : snapshot.needsReview;
  final noProposals = snapshot.needsReview.isEmpty && snapshot.resolved.isEmpty;
  final now = snapshot.loadedAt;

  return templateLoader.trellis.renderFragment(
    templateLoader.source('improvements'),
    fragment: 'improvementsContent',
    context: {
      'bannerHtml': switch (snapshot.staleSince) {
        null => null,
        PullRequestStaleness(lastRefreshedAt: final at?) => bannerTemplate(
          'warning',
          "GitHub can't be reached. PR states are as of ${_refreshTime(at, now)} and may be out of date.",
        ),
        PullRequestStaleness() => bannerTemplate('warning', "GitHub can't be reached. PR states may be out of date."),
      },
      'rate': percent == null
          ? {
              'figure': '–',
              'detail': 'No resolved proposals yet',
              'label': 'Approval rate not available, no resolved proposals',
              'empty': true,
              'fillStyle': null,
            }
          : {
              'figure': '$percent%',
              'detail': '$approved approved ÷ $resolved resolved',
              'label': 'Approval rate $percent%, $approved approved of $resolved resolved',
              'empty': false,
              'fillStyle': 'width:$percent%',
            },
      'refreshNote': switch ((snapshot.staleSince, snapshot.refreshedAt)) {
        (PullRequestStaleness(lastRefreshedAt: final at?), _) =>
          'PR state from GitHub · last refreshed ${_refreshTime(at, now)}',
        (PullRequestStaleness(), _) => null,
        (null, final at?) => 'PR state from GitHub · refreshed ${_refreshTime(at, now)}',
        (null, null) => null,
      },
      'tabs': [
        for (final (value, label, count) in [
          (ImprovementsTab.needsReview, 'Needs review', snapshot.needsReview.length),
          (ImprovementsTab.resolved, 'Resolved', snapshot.resolved.length),
        ])
          {'label': '$label ($count)', 'href': improvementsHref(value), 'current': value == tab},
      ],
      'emptyHtml': switch ((noProposals, items.isEmpty, tab)) {
        (true, _, _) => emptyStateTemplate(
          title: 'No proposals yet',
          body: 'The improvement workflow raises a proposal when the same correction shows up in 3 separate runs.',
          actionHtml: _runWorkflowLink,
        ),
        (false, true, ImprovementsTab.needsReview) => emptyStateTemplate(
          title: 'Nothing to review',
          body: 'New proposals appear here when the improvement workflow raises one.',
        ),
        (false, true, ImprovementsTab.resolved) => emptyStateTemplate(
          title: 'Nothing resolved yet',
          body: 'A proposal moves here when its PR is merged or closed, or when you file, apply or dismiss its draft.',
        ),
        _ => null,
      },
      'cards': [
        for (final item in items)
          switch (filedForm) {
            (:final id, :final value, :final error) when id == item.proposal.id => proposalCardFragment(
              item,
              now: now,
              mode: ProposalCardMode.filed,
              filedValue: value,
              filedError: error,
            ),
            _ => proposalCardFragment(item, now: now),
          },
      ],
    },
  );
}

const _runWorkflowLink =
    '<a class="btn btn-primary" href="/workflows" hx-get="/workflows" hx-target="#main-content" '
    'hx-select="#main-content" hx-swap="outerHTML" hx-push-url="true" '
    'hx-select-oob="#topbar,#restart-banner-slot,#sidebar">Run the improvement workflow</a>';

/// One proposal's card, `#proposal-<id>`, in [mode]; [now] places its dates.
String proposalCardFragment(
  ImprovementInboxItem item, {
  required DateTime now,
  ProposalCardMode mode = ProposalCardMode.plain,
  String filedValue = '',
  String? filedError,
}) {
  final proposal = item.proposal;
  final open = proposal.state == ImprovementProposalState.open;
  final base = '/improvements/${Uri.encodeComponent(proposal.id)}';
  final kind = proposal.kind;
  final prNumber = _pullRequestNumber(proposal.url);
  final prName = prNumber == null ? 'PR' : 'PR #$prNumber';
  final prMissing = kind == ImprovementProposalKind.pullRequest && proposal.remoteStatus == 'not_found';
  final showActions = open && mode == ProposalCardMode.plain;
  final body = proposal.draftBody;

  return templateLoader.trellis.renderFragment(
    templateLoader.source('improvements'),
    fragment: 'proposalCard',
    context: {
      'domId': 'proposal-${proposal.id}',
      'problem': proposal.problem,
      'fix': proposal.fix,
      'badge': _badge(item, prName, now),
      'targetLabel': switch (proposal.target.kind) {
        ProposalTargetKind.projectFile => 'Project file',
        ProposalTargetKind.andthenSkill => 'AndThen skill',
      },
      'targetValue': proposal.target.value,
      'projectName': item.projectName,
      'raisedLabel': open ? formatRelativeTime(proposal.createdAt) : formatShortDate(proposal.createdAt, now: now),
      'raisedIso': proposal.createdAt.toUtc().toIso8601String(),
      'proposer': {
        'href': item.proposerRun?.href,
        'label': item.proposerRun == null ? null : '${item.proposerRun!.title} run',
      },
      'evidenceLabel': '${item.citations.length} ${item.citations.length == 1 ? 'run' : 'runs'}',
      'citations': [
        for (final (:citation, :run) in item.citations)
          {
            'href': run?.href,
            'title': run?.title,
            'kindLabel': switch (citation.kind) {
              CitedRunKind.task => 'Task',
              CitedRunKind.workflow => 'Workflow run',
            },
            'date': formatShortDate(citation.signalAt, now: now),
          },
      ],
      'draft': switch ((kind, body)) {
        (ImprovementProposalKind.issueDraft, final body?) when open => {
          'summary': 'View draft',
          'title': _draftTitle(body),
          'body': body,
          'copy': true,
        },
        (ImprovementProposalKind.patchDraft, final body?) when open => {
          'summary': 'View patch',
          'title': null,
          'body': body,
          'copy': false,
        },
        _ => null,
      },
      'actions': {
        'pr': showActions && kind == ImprovementProposalKind.pullRequest && !prMissing,
        'prHref': httpsUrlOrNull(proposal.url),
        'prLabel': 'Open $prName',
        'prMissing': showActions && prMissing,
        'issue': showActions && kind == ImprovementProposalKind.issueDraft,
        'patch': showActions && kind == ImprovementProposalKind.patchDraft,
        'unpublished': showActions && kind == null && !item.publishing,
        'publishing': item.publishing,
      },
      'publishError': item.publishError,
      'filedForm': open && mode == ProposalCardMode.filed && kind == ImprovementProposalKind.issueDraft
          ? {
              'inputId': 'issue-url-${proposal.id}',
              'errorId': 'issue-url-error-${proposal.id}',
              'value': filedValue,
              'error': filedError,
              'invalid': filedError == null ? null : 'true',
            }
          : null,
      'dismissConfirm':
          open &&
          mode == ProposalCardMode.dismiss &&
          !item.publishing &&
          (kind != ImprovementProposalKind.pullRequest || prMissing),
      'resolution': open ? null : _resolution(proposal, prName, now),
      'plainViewHref': base,
      'filedViewHref': '$base?view=filed',
      'dismissViewHref': '$base?view=dismiss',
      'filedHref': '$base/filed',
      'appliedHref': '$base/applied',
      'dismissHref': '$base/dismiss',
    },
  );
}

Map<String, String> _badge(ImprovementInboxItem item, String prName, DateTime now) {
  final proposal = item.proposal;
  return switch ((proposal.state, proposal.kind)) {
    (ImprovementProposalState.approved, _) => {'variant': 'status-badge-success', 'text': 'Approved'},
    (ImprovementProposalState.rejected, _) => {'variant': 'status-badge-muted', 'text': 'Rejected'},
    (_, ImprovementProposalKind.issueDraft) => {'variant': '', 'text': 'Issue draft'},
    (_, ImprovementProposalKind.patchDraft) => {'variant': '', 'text': 'Patch draft'},
    (_, ImprovementProposalKind.pullRequest) => {'variant': '', 'text': _pullRequestBadge(item, prName)},
    (_, null) when item.publishing => {'variant': 'status-badge-running', 'text': 'Publishing…'},
    (_, null) => {'variant': 'status-badge-warning', 'text': 'Not published'},
  };
}

String _pullRequestBadge(ImprovementInboxItem item, String prName) {
  final proposal = item.proposal;
  final refreshed = proposal.stateRefreshedAt;
  if (proposal.remoteStatus == 'not_found') return 'PR not found';
  if (refreshed == null || proposal.remoteStatus == null) return '$prName (state unknown)';
  final status = '$prName ${proposal.remoteStatus}';
  return item.refreshFailed ? '$status (as of ${_clock(refreshed)})' : status;
}

/// The resolution line: text before the link, the link itself, and text after it.
Map<String, String?> _resolution(ImprovementProposal proposal, String prName, DateTime now) {
  final resolvedAt = proposal.resolvedAt;
  final date = resolvedAt == null ? '' : formatShortDate(resolvedAt, now: now);
  final approved = proposal.state == ImprovementProposalState.approved;
  final url = proposal.url;
  Map<String, String?> line(String before, {String? linkText, String after = ''}) => {
    'before': before,
    'linkText': linkText,
    'href': linkText == null ? null : httpsUrlOrNull(url),
    'plainLink': linkText != null && httpsUrlOrNull(url) == null ? 'true' : null,
    'after': after,
  };

  return switch (proposal.kind) {
    ImprovementProposalKind.pullRequest when approved => line('', linkText: prName, after: ' merged $date'),
    ImprovementProposalKind.pullRequest when proposal.remoteStatus == 'not_found' => line(
      '$prName not found, dismissed $date',
    ),
    ImprovementProposalKind.pullRequest => line('', linkText: prName, after: ' closed without merge $date'),
    ImprovementProposalKind.issueDraft when approved && url != null => line(
      'Filed as ',
      linkText: _issueName(url),
      after: ' on $date',
    ),
    ImprovementProposalKind.issueDraft when approved => line('Filed on $date'),
    ImprovementProposalKind.issueDraft => line('Issue draft dismissed $date'),
    ImprovementProposalKind.patchDraft when approved => line('Patch draft marked applied $date'),
    ImprovementProposalKind.patchDraft => line('Patch draft dismissed $date'),
    null => line(approved ? 'Approved $date' : 'Rejected $date'),
  };
}

/// A github.com issue URL reads `<owner>/<repo> issue <n>`; any other URL reads as itself.
String _issueName(String url) {
  final uri = Uri.tryParse(url);
  if (uri != null && uri.host.toLowerCase() == 'github.com') {
    final segments = uri.pathSegments.where((segment) => segment.isNotEmpty).toList();
    if (segments case [final owner, final repo, 'issues', final number] when int.tryParse(number) != null) {
      return '$owner/$repo issue $number';
    }
  }
  return url;
}

int? _pullRequestNumber(String? url) {
  final segments = url == null ? const <String>[] : Uri.tryParse(url)?.pathSegments ?? const <String>[];
  final pull = segments.indexOf('pull');
  return pull < 0 || pull + 1 >= segments.length ? null : int.tryParse(segments[pull + 1]);
}

/// `HH:mm`, with `d MMM` before it when [time] is not on [now]'s day; server-local.
String _refreshTime(DateTime time, DateTime now) {
  final local = time.toLocal();
  final today = now.toLocal();
  final sameDay = local.year == today.year && local.month == today.month && local.day == today.day;
  return sameDay ? _clock(local) : '${formatShortDate(local, now: today)} ${_clock(local)}';
}

String _clock(DateTime time) {
  final local = time.toLocal();
  return '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
}

/// The first line of the stored body, without a Markdown heading marker the draft opens with.
String _draftTitle(String body) => body.split('\n').first.trim().replaceFirst(RegExp(r'^#+\s*'), '');
