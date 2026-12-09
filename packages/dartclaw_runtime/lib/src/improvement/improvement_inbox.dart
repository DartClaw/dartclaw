import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun, WorkflowService, workflowImprovementReport;

import '../task/pr_creator.dart';
import '../task/task_service.dart';
import 'improvement_run_completion.dart';

/// What an inbox action did to the proposal it named.
enum ImprovementAction {
  done,
  notFound,
  alreadyResolved,

  /// The action is not one this proposal's kind takes.
  notApplicable,

  /// The filed issue URL is not empty and not an absolute `https` URL with a host.
  invalidIssueUrl,
}

/// A run the inbox links to: its title and detail page.
typedef ImprovementRunLink = ({String title, String href});

/// One cited run: the citation as stored, and the run it names, or `null` once that run is deleted.
typedef ImprovementCitation = ({CitedRun citation, ImprovementRunLink? run});

/// A run one load read: its link, and the workflow run itself when it is one.
typedef _LoadedRun = ({ImprovementRunLink link, WorkflowRun? workflowRun});

/// One proposal with what the page shows beside it.
final class ImprovementInboxItem {
  const new({
    required this.proposal,
    required this.projectName,
    required this.proposerRun,
    required this.citations,
    this.refreshFailed = false,
    this.publishError,
    this.publishing = false,
  });

  final ImprovementProposal proposal;

  /// The project's name, else its id.
  final String projectName;

  /// The improvement run that raised the proposal, titled by its definition name, or `null` once deleted.
  final ImprovementRunLink? proposerRun;
  final List<ImprovementCitation> citations;

  /// Whether this load could not read the proposal's pull request from GitHub, leaving its last known state.
  final bool refreshFailed;

  /// For an open proposal never published, the error its proposer run reported when publishing threw, else `null`.
  final String? publishError;

  /// Whether this open proposal is never published yet because its proposer run is still publishing it: the run is
  /// not terminal and reported no publish error. A proposal still publishing cannot be dismissed.
  final bool publishing;
}

/// When the PR states a load could not refresh were last read: [lastRefreshedAt] is the oldest, or `null` when one
/// was never read.
final class PullRequestStaleness {
  const new(this.lastRefreshedAt);

  final DateTime? lastRefreshedAt;
}

/// The inbox as one load found it.
final class ImprovementInboxSnapshot {
  const new({
    required this.loadedAt,
    required this.needsReview,
    required this.resolved,
    this.refreshedAt,
    this.staleSince,
  });

  /// The time the snapshot was taken.
  final DateTime loadedAt;

  /// Open proposals, newest first.
  final List<ImprovementInboxItem> needsReview;

  /// Approved and rejected proposals, newest first.
  final List<ImprovementInboxItem> resolved;

  /// This load's time when it read at least one open PR from GitHub, else `null`.
  final DateTime? refreshedAt;

  /// Set when GitHub could not be asked about an open PR; `null` when every read succeeded.
  final PullRequestStaleness? staleSince;

  int get approvedCount => resolved.where((item) => item.proposal.state == ImprovementProposalState.approved).length;

  int get rejectedCount => resolved.where((item) => item.proposal.state == ImprovementProposalState.rejected).length;
}

/// [value] when it is an absolute `https` URL with a host, else `null`: the one test for a link the inbox renders and
/// for an issue URL it records.
String? httpsUrlOrNull(String? value) {
  final uri = value == null ? null : Uri.tryParse(value);
  return uri != null && uri.isAbsolute && uri.scheme == 'https' && uri.host.isNotEmpty ? value : null;
}

/// The improvement inbox's one authority: refreshes open PR proposals from GitHub, builds what the page shows, and
/// settles drafts.
///
/// Outside tests nothing else changes a proposal's state. Each repository write opens its own transaction, so the
/// inbox calls them one proposal at a time and outside any transaction; a write that loses a race to a concurrent
/// load or action returns `false`, which reads as already settled.
class ImprovementInbox {
  new({
    required ImprovementProposalRepository proposals,
    required PrCreator pullRequests,
    ProjectService? projects,
    TaskService? tasks,
    WorkflowService? workflows,
  }) : _proposals = proposals,
       _pullRequests = pullRequests,
       _projects = projects,
       _tasks = tasks,
       _workflows = workflows;

  final ImprovementProposalRepository _proposals;
  final PrCreator _pullRequests;
  final ProjectService? _projects;
  final TaskService? _tasks;
  final WorkflowService? _workflows;

  static const _pageSize = 100;

  /// The open PR proposals the last refreshing load could not read, kept so a load without refresh still reports them.
  Set<String> _lastRefreshFailed = const {};

  /// Reads each open PR proposal from GitHub, records each answer, then returns every proposal.
  ///
  /// The reads run concurrently and carry no timer of their own: [PrCreator]'s read timeout bounds them, so a silent
  /// GitHub costs one timeout per load. With [refresh] false GitHub is not asked, as after an action:
  /// [ImprovementInboxSnapshot.refreshedAt] is the latest refresh recorded on an open PR proposal, and the proposals the
  /// last refreshing load could not read stay marked failed, with [ImprovementInboxSnapshot.staleSince] set.
  Future<ImprovementInboxSnapshot> load({DateTime? now, bool refresh = true}) async {
    final at = now ?? DateTime.now();
    final openPullRequests = [
      for (final proposal in await _all())
        if (proposal.state == ImprovementProposalState.open && proposal.kind == ImprovementProposalKind.pullRequest)
          proposal,
    ];
    final answered = refresh
        ? await Future.wait([for (final proposal in openPullRequests) _refresh(proposal, at)])
        : const <bool>[];
    final failed = [
      for (final (index, proposal) in openPullRequests.indexed)
        if (refresh ? !answered[index] : _lastRefreshFailed.contains(proposal.id)) proposal,
    ];
    if (refresh) _lastRefreshFailed = {for (final proposal in failed) proposal.id};

    final names = <String, String>{};
    final runs = <String, _LoadedRun?>{};
    final failedIds = {for (final proposal in failed) proposal.id};
    final needsReview = <ImprovementInboxItem>[];
    final resolved = <ImprovementInboxItem>[];
    DateTime? latestRecorded;
    for (final proposal in await _all()) {
      final item = await _item(proposal, names, runs, refreshFailed: failedIds.contains(proposal.id));
      final open = proposal.state == ImprovementProposalState.open;
      (open ? needsReview : resolved).add(item);
      final recorded = proposal.stateRefreshedAt;
      if (open && recorded != null && (latestRecorded == null || recorded.isAfter(latestRecorded))) {
        latestRecorded = recorded;
      }
    }
    return ImprovementInboxSnapshot(
      loadedAt: at,
      needsReview: needsReview,
      resolved: resolved,
      refreshedAt: refresh ? (answered.contains(true) ? at : null) : latestRecorded,
      staleSince: failed.isEmpty ? null : PullRequestStaleness(_oldestRefresh(failed)),
    );
  }

  /// Proposal [id] as the page shows it, read without a refresh, or `null` when there is none.
  Future<ImprovementInboxItem?> item(String id) async {
    final proposal = await _proposals.getProposal(id);
    return proposal == null ? null : _item(proposal, {}, {}, refreshFailed: false);
  }

  /// Approves issue draft [id] as filed, recording [issueUrl] when it is not empty.
  Future<ImprovementAction> markFiled(String id, {String? issueUrl, DateTime? now}) async {
    final url = issueUrl?.trim();
    return _settle(
      id,
      appliesTo: (proposal) => proposal.kind == ImprovementProposalKind.issueDraft,
      validate: () => url == null || url.isEmpty || httpsUrlOrNull(url) != null,
      write: () => _proposals.resolveDraft(
        id,
        state: ImprovementProposalState.approved,
        at: now ?? DateTime.now(),
        issueUrl: url == null || url.isEmpty ? null : url,
      ),
    );
  }

  /// Approves patch draft [id] as applied.
  Future<ImprovementAction> markApplied(String id, {DateTime? now}) => _settle(
    id,
    appliesTo: (proposal) => proposal.kind == ImprovementProposalKind.patchDraft,
    write: () => _proposals.resolveDraft(id, state: ImprovementProposalState.approved, at: now ?? DateTime.now()),
  );

  /// Rejects draft [id], PR proposal [id] whose PR GitHub last answered as not found, or proposal [id] never published
  /// once its publishing is over ([ImprovementInboxItem.publishing] is false).
  ///
  /// A PR GitHub still finds has no dismiss: its merge or close decides it. Each is a rejection of the pattern, so it
  /// is raised again only on 3 citing runs newer than the dismissal.
  Future<ImprovementAction> dismiss(String id, {DateTime? now}) async {
    final at = now ?? DateTime.now();
    final item = await this.item(id);
    final proposal = item?.proposal;
    return _settle(
      id,
      proposal: proposal,
      appliesTo: (proposal) => switch (proposal.kind) {
        ImprovementProposalKind.issueDraft || ImprovementProposalKind.patchDraft => true,
        null => !item!.publishing,
        ImprovementProposalKind.pullRequest => proposal.remoteStatus == 'not_found',
      },
      write: () => switch (proposal?.kind) {
        ImprovementProposalKind.pullRequest => _proposals.recordPullRequestState(
          id,
          remoteStatus: 'not_found',
          state: ImprovementProposalState.rejected,
          refreshedAt: at,
        ),
        null => _proposals.rejectUnpublished(id, at: at),
        _ => _proposals.resolveDraft(id, state: ImprovementProposalState.rejected, at: at),
      },
    );
  }

  Future<ImprovementAction> _settle(
    String id, {
    ImprovementProposal? proposal,
    required bool Function(ImprovementProposal proposal) appliesTo,
    bool Function()? validate,
    required Future<bool> Function() write,
  }) async {
    final current = proposal ?? await _proposals.getProposal(id);
    if (current == null) return ImprovementAction.notFound;
    if (current.state != ImprovementProposalState.open) return ImprovementAction.alreadyResolved;
    if (!appliesTo(current)) return ImprovementAction.notApplicable;
    if (validate != null && !validate()) return ImprovementAction.invalidIssueUrl;
    return await write() ? ImprovementAction.done : ImprovementAction.alreadyResolved;
  }

  /// Records GitHub's answer for [proposal]; `false` when GitHub could not be asked.
  Future<bool> _refresh(ImprovementProposal proposal, DateTime at) async {
    final project = await _projects?.get(proposal.projectId);
    final url = proposal.url;
    if (project == null || url == null) return false;
    switch (await _pullRequests.readPullRequestState(project: project, url: url)) {
      case PullRequestStateUnavailable():
        return false;
      case PullRequestStateRead(:final remoteStatus):
        // A `false` here is a concurrent load or dismiss that settled it first, which the re-read shows.
        await _proposals.recordPullRequestState(
          proposal.id,
          remoteStatus: remoteStatus,
          state: switch (remoteStatus) {
            'merged' => ImprovementProposalState.approved,
            'closed' => ImprovementProposalState.rejected,
            _ => ImprovementProposalState.open,
          },
          refreshedAt: at,
        );
        return true;
    }
  }

  static DateTime? _oldestRefresh(List<ImprovementProposal> failed) {
    DateTime? oldest;
    for (final proposal in failed) {
      final refreshed = proposal.stateRefreshedAt;
      if (refreshed == null) return null;
      if (oldest == null || refreshed.isBefore(oldest)) oldest = refreshed;
    }
    return oldest;
  }

  Future<List<ImprovementProposal>> _all() async {
    final all = <ImprovementProposal>[];
    while (true) {
      final page = await _proposals.listProposals(limit: _pageSize, offset: all.length);
      all.addAll(page);
      if (page.length < _pageSize) return all;
    }
  }

  Future<ImprovementInboxItem> _item(
    ImprovementProposal proposal,
    Map<String, String> names,
    Map<String, _LoadedRun?> runs, {
    required bool refreshFailed,
  }) async {
    Future<_LoadedRun?> run(String id, CitedRunKind kind) async {
      final key = '${kind.name}:$id';
      if (runs.containsKey(key)) return runs[key];
      return runs[key] = switch (kind) {
        CitedRunKind.task => switch (await _tasks?.get(id)) {
          final task? => (link: (title: task.title, href: '/tasks/${Uri.encodeComponent(id)}'), workflowRun: null),
          null => null,
        },
        CitedRunKind.workflow => switch (await _workflows?.get(id)) {
          final workflowRun? => (
            link: (title: workflowRun.definitionName, href: '/workflows/${Uri.encodeComponent(id)}'),
            workflowRun: workflowRun,
          ),
          null => null,
        },
      };
    }

    final projectName = names[proposal.projectId] ??= switch (await _projects?.get(proposal.projectId)) {
      final project? when project.name.trim().isNotEmpty => project.name,
      _ => proposal.projectId,
    };
    final proposer = await run(proposal.runId, CitedRunKind.workflow);
    final proposerRun = proposer?.workflowRun;
    final report = proposerRun == null ? null : workflowImprovementReport(proposerRun);
    final unpublished = proposal.state == ImprovementProposalState.open && proposal.kind == null;
    final publishError = unpublished && report != null
        ? ImprovementRunCompletion.publishFailure(report, proposal.id)
        : null;
    return ImprovementInboxItem(
      proposal: proposal,
      projectName: projectName,
      proposerRun: proposer?.link,
      citations: [
        for (final citation in proposal.citedRuns)
          (citation: citation, run: (await run(citation.id, citation.kind))?.link),
      ],
      refreshFailed: refreshFailed,
      publishError: publishError,
      // The completion publishes before the run's completing write, so a live run may still be publishing.
      publishing: unpublished && publishError == null && proposerRun != null && !proposerRun.status.terminal,
    );
  }
}
