import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowGitPublishResult, WorkflowPublishStatus, WorkflowPullRequest, WorkflowRun;
import 'package:logging/logging.dart';

import '../project/project_auth_support.dart' show GitHubRepositoryRef, describeProjectAuth;
import '../runtime/workflow_git_support.dart'
    show WorkflowFileCommit, commitWorkflowFileOnBranch, deleteWorkflowLocalBranch;
import '../task/execution_surface.dart' show isExecutionSurfacePath;

/// Pushes [branch] of [projectId] and opens [pullRequest] for it, recording both as artifacts of [runId].
typedef ImprovementBranchPublish = Future<WorkflowGitPublishResult> Function({
  required String runId,
  required String projectId,
  required String branch,
  required WorkflowPullRequest pullRequest,
});

/// Why a project proposal became a patch draft instead of a pull request.
enum ImprovementDraftReason {
  /// The target is an execution-surface path, which the host holds before pushing.
  heldPath('held_path'),

  /// The project has no GitHub pull-request strategy, or this runtime publishes nothing.
  noPrStrategy('no_pr_strategy'),

  /// The project's GitHub credential is missing or not usable.
  credentialUnusable('credential_unusable'),

  /// The push or the pull request failed.
  publishFailed('publish_failed');

  /// The report's spelling.
  final String wireName;

  new(this.wireName);
}

typedef _Patch = ({String diff, String baseRef});

/// How one proposal was published: [kind] is `null` when the proposal was no longer open and unpublished.
typedef ImprovementPublication = ({ImprovementProposalKind? kind, String? url, ImprovementDraftReason? draftReason});

/// Publishes one raised [proposal] of [run]; [content] is a project file's full new content.
typedef ImprovementPublish = Future<ImprovementPublication> Function(
  WorkflowRun run,
  ImprovementProposal proposal, {
  String? content,
});

/// The only writer of improvement branches, pull requests and drafts.
///
/// Publishing never fails a run over one proposal: whatever stops a pull request becomes a patch draft carrying the
/// reason. The project checkout keeps its HEAD, branch and working tree, and no `dartclaw/improve/*` branch stays in it.
final class ImprovementPublisher {
  /// Creates the publisher; [baseUrl] prefixes the run links, and [publishesNothing] marks the zero-server lane,
  /// which opens no pull request.
  new({
    required ImprovementProposalRepository proposals,
    required ProjectService projectService,
    required CredentialsConfig credentials,
    required ImprovementBranchPublish publishBranch,
    String? baseUrl,
    bool publishesNothing = false,
  }) : _proposals = proposals,
       _projectService = projectService,
       _credentials = credentials,
       _publishBranch = publishBranch,
       _baseUrl = _trimTrailingSlash(baseUrl),
       _publishesNothing = publishesNothing;

  static final _log = Logger('ImprovementPublisher');

  final ImprovementProposalRepository _proposals;
  final ProjectService _projectService;
  final CredentialsConfig _credentials;
  final ImprovementBranchPublish _publishBranch;
  final String _baseUrl;
  final bool _publishesNothing;

  static String _branchFor(ImprovementProposal proposal) => 'dartclaw/improve/${proposal.id}';

  /// Publishes [proposal], raised by [run]: an issue draft for an AndThen skill, else a pull request for [content] as
  /// the target file's full new content, or a patch draft when the host cannot open one.
  Future<ImprovementPublication> publish(WorkflowRun run, ImprovementProposal proposal, {String? content}) async {
    if (proposal.target.kind == ProposalTargetKind.andthenSkill) {
      return _draft(proposal, ImprovementProposalKind.issueDraft, _issueDraftBody(proposal));
    }
    final project = await _projectService.get(proposal.projectId);
    if (project == null || content == null) {
      final detail = project == null
          ? 'Project "${proposal.projectId}" has no record on this runtime, so no branch was cut.'
          : 'The run no longer holds the proposed content, so no branch was cut.';
      return _patchDraft(proposal, ImprovementDraftReason.noPrStrategy, detail, content: content);
    }
    final branch = _branchFor(proposal);
    try {
      final String baseRef;
      final WorkflowFileCommit commit;
      try {
        baseRef = await _projectService.resolveWorkflowBaseRef(project);
        commit = await commitWorkflowFileOnBranch(
          projectDir: project.localPath,
          branch: branch,
          baseRef: baseRef,
          path: proposal.target.value,
          content: content,
          commitMessage: '${_title(proposal)}\n\nImprovement proposal ${proposal.id} from run ${proposal.runId}.',
        );
      } catch (error) {
        _log.warning('Improvement proposal ${proposal.id}: no branch cut: $error');
        return await _patchDraft(
          proposal,
          ImprovementDraftReason.publishFailed,
          'No branch was cut: $error',
          content: content,
        );
      }
      final patch = (diff: commit.diff, baseRef: baseRef);
      if (_unpublishable(project, proposal) case (final reason, final detail)) {
        return await _patchDraft(proposal, reason, detail, patch: patch);
      }
      WorkflowGitPublishResult result;
      try {
        result = await _publishBranch(
          runId: run.id,
          projectId: project.id,
          branch: branch,
          pullRequest: WorkflowPullRequest(title: _title(proposal), body: _pullRequestBody(proposal)),
        );
      } catch (error) {
        result = WorkflowGitPublishResult(
          status: WorkflowPublishStatus.failed,
          branch: branch,
          remote: 'origin',
          prUrl: '',
          error: '$error',
        );
      }
      if (result.status == WorkflowPublishStatus.success && result.prUrl.isNotEmpty) {
        final stored = await _proposals.setPullRequest(proposal.id, url: result.prUrl);
        return (kind: stored ? ImprovementProposalKind.pullRequest : null, url: result.prUrl, draftReason: null);
      }
      final detail = result.error ?? 'Publishing ended ${result.status.name} without a pull request.';
      return await _patchDraft(proposal, ImprovementDraftReason.publishFailed, detail, patch: patch);
    } finally {
      try {
        await deleteWorkflowLocalBranch(projectDir: project.localPath, branch: branch);
      } catch (error) {
        _log.warning('Improvement proposal ${proposal.id}: branch $branch not deleted: $error');
      }
    }
  }

  /// The reason the host cannot open a pull request for [proposal] on [project], or `null` when it can.
  (ImprovementDraftReason, String)? _unpublishable(Project project, ImprovementProposal proposal) {
    if (isExecutionSurfacePath(proposal.target.value)) {
      return (
        ImprovementDraftReason.heldPath,
        '`${proposal.target.value}` is an execution-surface path, which the host holds for review before pushing.',
      );
    }
    if (_publishesNothing) {
      return (ImprovementDraftReason.noPrStrategy, 'This runtime opens no pull requests.');
    }
    if (project.pr.strategy != PrStrategy.githubPr) {
      return (ImprovementDraftReason.noPrStrategy, 'Project "${project.id}" does not use the `github-pr` strategy.');
    }
    if (GitHubRepositoryRef.tryParse(project.remoteUrl) == null) {
      return (ImprovementDraftReason.noPrStrategy, 'Project "${project.id}" has no github.com remote.');
    }
    final auth = describeProjectAuth(project, _credentials);
    final credentialsRef = project.credentialsRef;
    final hasToken = credentialsRef != null && (_credentials[credentialsRef]?.isPresent ?? false);
    if (auth == null || !auth.compatible || !hasToken) {
      return (
        ImprovementDraftReason.credentialUnusable,
        auth?.errorMessage ?? 'Project "${project.id}" has no usable GitHub token credential.',
      );
    }
    return null;
  }

  Future<ImprovementPublication> _patchDraft(
    ImprovementProposal proposal,
    ImprovementDraftReason reason,
    String detail, {
    _Patch? patch,
    String? content,
  }) async {
    final publication = await _draft(
      proposal,
      ImprovementProposalKind.patchDraft,
      _patchDraftBody(proposal, reason, detail, patch: patch, content: content),
    );
    return (kind: publication.kind, url: null, draftReason: reason);
  }

  Future<ImprovementPublication> _draft(ImprovementProposal proposal, ImprovementProposalKind kind, String body) async {
    final stored = await _proposals.setDraft(proposal.id, kind: kind, body: body);
    return (kind: stored ? kind : null, url: null, draftReason: null);
  }

  /// The one title wording: pull request, issue draft and patch draft.
  static String _title(ImprovementProposal proposal) => 'Improve ${proposal.target.value}: ${proposal.pattern}';

  String _pullRequestBody(ImprovementProposal proposal) =>
      [..._problemAndFix(proposal), ..._citations(proposal)].join('\n\n');

  String _issueDraftBody(ImprovementProposal proposal) => [
    _title(proposal),
    ..._problemAndFix(proposal),
    '## Skill\n\n`${proposal.target.value}`',
    ..._citations(proposal),
  ].join('\n\n');

  String _patchDraftBody(
    ImprovementProposal proposal,
    ImprovementDraftReason reason,
    String detail, {
    _Patch? patch,
    String? content,
  }) => [
    _title(proposal),
    ..._problemAndFix(proposal),
    ..._citations(proposal),
    '## Not published\n\n$detail (`${reason.wireName}`)',
    if (patch != null)
      '## Patch\n\nApplies with `git apply` to `${patch.baseRef}`.\n\n${_fenced(patch.diff, 'diff')}'
    else if (content != null)
      '## Proposed content of `${proposal.target.value}`\n\n${_fenced(content, '')}',
  ].join('\n\n');

  static List<String> _problemAndFix(ImprovementProposal proposal) => [
    '## Problem\n\n${proposal.problem}',
    '## Fix\n\n${proposal.fix}',
  ];

  List<String> _citations(ImprovementProposal proposal) => [
    '## Cited runs\n\n${[for (final run in proposal.citedRuns) '- [${run.kind.name} ${run.id}](${_runLink(run)})'].join('\n')}',
    'Proposed by improvement run [${proposal.runId}]($_baseUrl/workflows/${proposal.runId}) on '
        '${proposal.evidenceCount} runs of evidence.',
  ];

  String _runLink(CitedRun run) => switch (run.kind) {
    CitedRunKind.workflow => '$_baseUrl/workflows/${run.id}',
    CitedRunKind.task => '$_baseUrl/tasks/${run.id}',
  };

  /// [text] in a code fence longer than any backtick run inside it, so model-written content cannot close it early.
  static String _fenced(String text, String info) {
    final longest = RegExp('`+')
        .allMatches(text)
        .fold(0, (longest, match) => match.end - match.start > longest ? match.end - match.start : longest);
    final fence = '`' * (longest < 3 ? 3 : longest + 1);
    return '$fence$info\n${text.endsWith('\n') ? text : '$text\n'}$fence';
  }

  static String _trimTrailingSlash(String? url) {
    final trimmed = url?.trim() ?? '';
    return trimmed.endsWith('/') ? trimmed.substring(0, trimmed.length - 1) : trimmed;
  }
}
