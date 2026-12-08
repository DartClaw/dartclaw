import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowRun, WorkflowRunRepository, workflowImprovementContextKey;

/// The FIS's "inbox fixture": projects `website`, `cookbook` and `intranet`, open proposals A, B and C and resolved
/// G, D, E, F and H, each newest first within its tab. Times are server-local, as the page shows them.
abstract final class InboxFixture {
  static const proposerRunId = 'run-proposer';
  static const deletedTaskId = 'task-deleted';
  static const prA = 'https://github.com/acme/website/pull/212';
  static const issueG = 'https://github.com/IT-HUSET/andthen/issues/87';

  static final aRefreshedAt = DateTime(2026, 11, 20, 14, 2);

  static const credentials = CredentialsConfig(entries: {'gh': CredentialEntry.githubToken(token: 'ghp_inbox')});

  static final projects = [
    _project('website', 'Website'),
    _project('cookbook', 'Cookbook'),
    _project('intranet', 'Intranet'),
  ];

  static const projectFileA = ProposalTarget(
    kind: ProposalTargetKind.projectFile,
    value: 'workflows/implement-story.yaml',
  );
  static const skillB = ProposalTarget(kind: ProposalTargetKind.andthenSkill, value: 'andthen:review');
  static const projectFileC = ProposalTarget(
    kind: ProposalTargetKind.projectFile,
    value: '.agents/skills/spec-notes/SKILL.md',
  );

  static List<CitedRun> _cites(List<(String, CitedRunKind)> runs, DateTime from) => [
    for (final (index, (id, kind)) in runs.indexed)
      CitedRun(
        id: id,
        kind: kind,
        signalAt: from.subtract(Duration(days: index * 2)),
      ),
  ];

  static final _threeRuns = [
    ('task-1', CitedRunKind.task),
    ('run-1', CitedRunKind.workflow),
    ('task-2', CitedRunKind.task),
  ];

  static ImprovementProposal proposal(
    String id, {
    required String project,
    required String problem,
    required ProposalTarget target,
    required DateTime createdAt,
    ImprovementProposalKind? kind,
    String? url,
    String? draftBody,
    ImprovementProposalState state = ImprovementProposalState.open,
    String? remoteStatus,
    DateTime? stateRefreshedAt,
    DateTime? resolvedAt,
    List<CitedRun>? citedRuns,
  }) {
    final cited = citedRuns ?? _cites(_threeRuns, createdAt.subtract(const Duration(days: 1)));
    return ImprovementProposal(
      id: id,
      projectId: project,
      runId: proposerRunId,
      pattern: 'pattern $id',
      problem: problem,
      fix: 'Fix for $id.',
      target: target,
      citedRuns: cited,
      evidenceCount: cited.length,
      kind: kind,
      url: url,
      draftBody: draftBody,
      state: state,
      remoteStatus: remoteStatus,
      stateRefreshedAt: stateRefreshedAt,
      createdAt: createdAt,
      resolvedAt: resolvedAt,
    );
  }

  static final a = proposal(
    'proposal-a',
    project: 'website',
    problem: "Implementation starts before the project's skills are read",
    target: projectFileA,
    createdAt: DateTime(2026, 11, 25, 9),
    kind: ImprovementProposalKind.pullRequest,
    url: prA,
    remoteStatus: 'open',
    stateRefreshedAt: aRefreshedAt,
  );

  static final b = proposal(
    'proposal-b',
    project: 'cookbook',
    problem: 'Review step reports style nits as gating findings',
    target: skillB,
    createdAt: DateTime(2026, 11, 24, 9),
    kind: ImprovementProposalKind.issueDraft,
    draftBody: 'Review skill reports style nits as gating findings\n\nThe review step gates on style nits.',
    citedRuns: _cites([
      ('run-1', CitedRunKind.workflow),
      ('task-1', CitedRunKind.task),
      (deletedTaskId, CitedRunKind.task),
      ('run-2', CitedRunKind.workflow),
    ], DateTime(2026, 11, 15, 10)),
  );

  static final c = proposal(
    'proposal-c',
    project: 'intranet',
    problem: 'Spec step omits the test plan section',
    target: projectFileC,
    createdAt: DateTime(2026, 11, 23, 9),
    kind: ImprovementProposalKind.patchDraft,
    draftBody: '--- a/.agents/skills/spec-notes/SKILL.md\n+++ b/.agents/skills/spec-notes/SKILL.md\n+## Test plan',
  );

  static final g = proposal(
    'proposal-g',
    project: 'website',
    problem: 'Exec-plan retries a failing test step without reading the failure',
    target: const ProposalTarget(kind: ProposalTargetKind.andthenSkill, value: 'andthen:exec-plan'),
    createdAt: DateTime(2026, 11, 13, 9),
    kind: ImprovementProposalKind.issueDraft,
    draftBody: 'Exec-plan retries blindly\n\nBody.',
    url: issueG,
    state: ImprovementProposalState.approved,
    resolvedAt: DateTime(2026, 11, 15, 11),
  );

  static final d = proposal(
    'proposal-d',
    project: 'website',
    problem: "Implement step skips the project's lint command before review",
    target: projectFileA,
    createdAt: DateTime(2026, 11, 10, 9),
    kind: ImprovementProposalKind.pullRequest,
    url: 'https://github.com/acme/website/pull/198',
    state: ImprovementProposalState.approved,
    remoteStatus: 'merged',
    stateRefreshedAt: DateTime(2026, 11, 12, 8),
    resolvedAt: DateTime(2026, 11, 12, 8),
  );

  static final e = proposal(
    'proposal-e',
    project: 'cookbook',
    problem: 'Plan step splits single-file changes into several stories',
    target: const ProposalTarget(kind: ProposalTargetKind.projectFile, value: 'workflows/plan-and-build.yaml'),
    createdAt: DateTime(2026, 11, 6, 9),
    kind: ImprovementProposalKind.pullRequest,
    url: 'https://github.com/acme/cookbook/pull/201',
    state: ImprovementProposalState.rejected,
    remoteStatus: 'closed',
    stateRefreshedAt: DateTime(2026, 11, 9, 8),
    resolvedAt: DateTime(2026, 11, 9, 8),
  );

  static final f = proposal(
    'proposal-f',
    project: 'intranet',
    problem: 'Plan skill asks clarifying questions the PRD already answers',
    target: const ProposalTarget(kind: ProposalTargetKind.andthenSkill, value: 'andthen:plan'),
    createdAt: DateTime(2026, 11, 1, 9),
    kind: ImprovementProposalKind.issueDraft,
    draftBody: 'Plan skill re-asks\n\nBody.',
    state: ImprovementProposalState.rejected,
    resolvedAt: DateTime(2026, 11, 3, 8),
  );

  static final h = proposal(
    'proposal-h',
    project: 'intranet',
    problem: 'Release notes step skips the upgrade notes heading',
    target: const ProposalTarget(kind: ProposalTargetKind.projectFile, value: '.agents/skills/release-notes/SKILL.md'),
    createdAt: DateTime(2026, 10, 28, 9),
    kind: ImprovementProposalKind.patchDraft,
    draftBody: '+## Upgrade notes',
    state: ImprovementProposalState.approved,
    resolvedAt: DateTime(2026, 11, 1, 8),
  );

  static List<ImprovementProposal> get all => [a, b, c, g, d, e, f, h];

  /// An open proposal whose publishing threw, so it has no kind; not in [all].
  static final unpublished = proposal(
    'proposal-u',
    project: 'website',
    problem: 'Implement step edits files before running the project setup',
    target: const ProposalTarget(kind: ProposalTargetKind.projectFile, value: 'workflows/setup.yaml'),
    createdAt: DateTime(2026, 11, 26, 9),
  );

  /// The detail [ImprovementRunCompletion] reports for [unpublished]'s failed publish.
  static const unpublishedDetail = 'Not published: Bad state: project store unavailable';

  /// The proposer run in [proposerStatus], storing [proposerReport] as its improvement report, and every cited run but
  /// [deletedTaskId].
  static Future<void> seedRuns(
    TaskRepository tasks,
    WorkflowRunRepository runs, {
    Map<String, Object?>? proposerReport,
    WorkflowRunStatus proposerStatus = WorkflowRunStatus.completed,
  }) async {
    final at = DateTime(2026, 11, 1);
    for (final (id, title) in [('task-1', 'Add retry to webhook sender'), ('task-2', 'Migrate settings page')]) {
      await tasks.insert(Task(id: id, title: title, description: title, createdAt: at));
    }
    for (final (id, name) in [
      (proposerRunId, 'improvement-proposals'),
      ('run-1', 'implement-story'),
      ('run-2', 'review'),
    ]) {
      await runs.insert(
        WorkflowRun(
          id: id,
          definitionName: name,
          status: id == proposerRunId ? proposerStatus : WorkflowRunStatus.completed,
          startedAt: at,
          updatedAt: at,
          contextJson: {
            if (id == proposerRunId && proposerReport != null) workflowImprovementContextKey: proposerReport,
          },
        ),
      );
    }
  }
}

Project _project(String id, String name) => Project(
  id: id,
  name: name,
  remoteUrl: 'https://github.com/acme/$id.git',
  localPath: '/projects/$id',
  defaultBranch: 'main',
  credentialsRef: 'gh',
  status: ProjectStatus.ready,
  createdAt: DateTime(2026, 1, 1),
);

typedef GitHubCall = ({String method, Uri uri, Map<String, String> headers});

/// A GitHub API runner answering each PR path from [answers] (`path → (status, body)`), recording every call.
Future<({int statusCode, String body})> Function(
  String method,
  Uri uri, {
  required Map<String, String> headers,
  String? body,
})
gitHubAnswering(Map<String, (int, String)> answers, List<GitHubCall> calls) =>
    (method, uri, {required headers, body}) async {
      calls.add((method: method, uri: uri, headers: headers));
      final (status, answer) = answers[uri.path] ?? (500, 'no fixture answer for ${uri.path}');
      return (statusCode: status, body: answer);
    };

/// GitHub's pull request bodies by state.
const prOpen = (200, '{"state":"open","merged":false}');
const prMerged = (200, '{"state":"closed","merged":true}');
const prClosed = (200, '{"state":"closed","merged":false}');
const prMissing = (404, '{"message":"Not Found"}');
