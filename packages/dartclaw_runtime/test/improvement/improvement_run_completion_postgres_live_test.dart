@Tags(['integration'])
library;

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show
        ImprovementDraftReason,
        ImprovementIntake,
        ImprovementPublication,
        ImprovementPublisher,
        ImprovementRunCompletion,
        PrCreated,
        PrCreator,
        PushError,
        PushRejected,
        PushResult,
        PushSuccess,
        RemotePushService,
        TaskService;
import 'package:dartclaw_runtime/src/improvement/improvement_inbox.dart';
import 'package:dartclaw_runtime/src/runtime/service_wiring.dart' show publishWorkflowBranchWithProjectAuth;
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeProjectService, InMemoryTaskRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowRun;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';
import '../task/task_review_test_support.dart' show FakePrCreator;
import 'improvement_fixtures.dart';

const _skillPath = '.agents/skills/impl/SKILL.md';
const _newSkill = '# Impl\n\nRead every skill under .agents/skills before the first edit.\n';

void main() {
  final u = DateTime.utc(2026, 10, 2, 12);

  WorkflowRun proposerRun(String id) => WorkflowRun(
    id: id,
    definitionName: 'propose-improvements',
    status: WorkflowRunStatus.running,
    startedAt: u,
    updatedAt: u,
    variablesJson: const {'PROJECT': 'acme'},
  );

  CitedRun task(String id) => CitedRun(id: id, kind: CitedRunKind.task, signalAt: u);

  /// Records that [runId] was supplied the task runs [taskIds] and workflow run `run-w` (with child task `task-c`).
  Future<void> supply(ImprovementFixtures f, String runId, List<String> taskIds) => f.proposals.recordSupply(
    SignalSupply(
      runId: runId,
      projectId: 'acme',
      readUntil: u,
      runs: {
        for (final id in taskIds) id: task(id),
        'run-w': CitedRun(id: 'run-w', kind: CitedRunKind.workflow, signalAt: u),
      },
      aliases: const {'task-c': 'run-w'},
      readAt: u,
    ),
  );

  Map<String, Object?> proposal(
    String pattern,
    String target,
    List<String> cited, {
    String kind = 'project_file',
    String? content = _newSkill,
  }) => {
    'pattern': pattern,
    'problem': 'The implementer edits before reading the skills.',
    'fix': 'Read the skills first.',
    'target': {'kind': kind, 'value': target},
    'cited_run_ids': cited,
    'content': ?content,
  };

  Future<void> withStore(Future<void> Function(ImprovementFixtures f) body) => withPostgresBackend((backend, _) async {
    await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
    await body(ImprovementFixtures(backend));
  });

  group('completion', () {
    /// A publisher that records each call and drafts nothing.
    late List<({String proposalId, String? content})> published;
    Future<ImprovementPublication> recordingPublish(
      WorkflowRun run,
      ImprovementProposal proposal, {
      String? content,
    }) async {
      published.add((proposalId: proposal.id, content: content));
      return (kind: ImprovementProposalKind.pullRequest, url: 'https://github.com/acme/acme/pull/1', draftReason: null);
    }

    setUp(() => published = []);

    test('scenario S04: disallowed paths and empty content are refused before the intake', () async {
      await withStore((f) async {
        await supply(f, 'run-r', ['task-a', 'task-b']);
        final completion = ImprovementRunCompletion(intake: ImprovementIntake(f.backend), publish: recordingPublish);
        const refusedPaths = [
          'lib/main.dart',
          '../acme/workflows/a.yaml',
          '/etc/x',
          'workflows/sub/a.yaml',
          'workflows/a.yml',
          '.claude/settings.json',
          '.agents/skills/dartclaw-merge-resolve/SKILL.md',
        ];
        const allowedPaths = ['workflows/a.yaml', '.claude/skills/x/SKILL.md', '.agents/skills/x/notes.md'];

        final report = await completion.record(proposerRun('run-r'), [
          for (final (i, path) in refusedPaths.indexed) proposal('refused pattern $i', path, ['task-a']),
          proposal('empty content', 'workflows/empty.yaml', ['task-a'], content: '  '),
          for (final (i, path) in allowedPaths.indexed) proposal('allowed pattern $i', path, ['task-a', 'task-b']),
        ]);

        final refused = report['refused']! as List<Object?>;
        expect(refused, [
          for (final (i, path) in refusedPaths.indexed)
            {'index': i, 'pattern': 'refused pattern $i', 'reason': 'path_not_allowed', 'detail': path},
          {
            'index': refusedPaths.length,
            'pattern': 'empty content',
            'reason': 'invalid',
            'detail': 'Empty content for workflows/empty.yaml',
          },
        ]);
        final heldBack = report['held_back']! as List<Object?>;
        expect([
          for (final entry in heldBack.cast<Map<String, Object?>>()) (entry['target']! as Map)['value'],
        ], allowedPaths);
        final stored = await f.proposals.listHeldPatterns('acme');
        expect({for (final held in stored) held.target.value}, allowedPaths.toSet());
        expect(published, isEmpty);
      });
    });

    test('scenario S05: one run reports a raised, a held-back, a duplicate and two refused patterns', () async {
      await withStore((f) async {
        await f.proposals.insertProposal(
          ImprovementProposal(
            id: 'proposal-open',
            projectId: 'acme',
            runId: 'run-previous',
            pattern: 'missing migration test',
            problem: 'Migrations ship without a test.',
            fix: 'Require a migration test.',
            target: const ProposalTarget(kind: ProposalTargetKind.andthenSkill, value: 'andthen:plan'),
            citedRuns: [task('task-a')],
            evidenceCount: 3,
            createdAt: u,
          ),
        );
        await supply(f, 'run-r', ['task-a', 'task-b', 'task-d']);
        final completion = ImprovementRunCompletion(intake: ImprovementIntake(f.backend), publish: recordingPublish);

        final report = await completion.record(proposerRun('run-r'), [
          proposal('skills not read first', _skillPath, ['task-a', 'task-c', 'task-b']),
          proposal('flaky retries', 'workflows/build.yaml', ['task-a', 'task-d']),
          proposal(
            'missing migration test',
            'andthen:plan',
            ['task-b', 'task-d'],
            kind: 'andthen_skill',
            content: null,
          ),
          proposal('invented runs', 'workflows/build.yaml', ['task-a', 'task-zz']),
          proposal('outside', 'lib/main.dart', ['task-a']),
        ]);

        expect(report['repeated'], isFalse);
        final raised = (report['raised']! as List<Object?>).single! as Map<String, Object?>;
        expect(raised['pattern'], 'skills not read first');
        expect(raised['target'], {'kind': 'project_file', 'value': _skillPath});
        expect(raised['cited_runs'], [
          {'id': 'task-a', 'kind': 'task'},
          {'id': 'run-w', 'kind': 'workflow'},
          {'id': 'task-b', 'kind': 'task'},
        ]);
        expect(raised['published'], 'pull_request');
        expect(raised['url'], 'https://github.com/acme/acme/pull/1');
        expect(published.single.content, _newSkill);
        expect(report['held_back'], [
          {
            'pattern': 'flaky retries',
            'target': {'kind': 'project_file', 'value': 'workflows/build.yaml'},
            'count': 2,
            'since_rejection': null,
          },
        ]);
        expect(report['duplicates'], [
          {
            'pattern': 'missing migration test',
            'target': {'kind': 'andthen_skill', 'value': 'andthen:plan'},
            'open_proposal_id': 'proposal-open',
            'new_citing_runs': [
              {'id': 'task-b', 'kind': 'task'},
              {'id': 'task-d', 'kind': 'task'},
            ],
          },
        ]);
        expect(report['refused'], [
          {'index': 3, 'pattern': 'invented runs', 'reason': 'not_supplied', 'detail': 'Not supplied: task-zz'},
          {'index': 4, 'pattern': 'outside', 'reason': 'path_not_allowed', 'detail': 'lib/main.dart'},
        ]);
      });
    });

    test('scenario S10: a completion run again after a crash publishes only the proposal still unpublished', () async {
      await withStore((f) async {
        await supply(f, 'run-r', ['task-a', 'task-b']);
        final proposals = [
          proposal('skills not read first', _skillPath, ['task-a', 'task-c', 'task-b']),
          proposal('plan before code', 'workflows/build.yaml', ['task-b', 'task-a', 'run-w'], content: 'name: b\n'),
        ];
        final crashing = ImprovementRunCompletion(
          intake: ImprovementIntake(f.backend),
          publish: (run, proposal, {content}) async {
            if (published.isNotEmpty) throw StateError('host died');
            await f.proposals.setPullRequest(proposal.id, url: 'https://github.com/acme/acme/pull/1');
            return recordingPublish(run, proposal, content: content);
          },
        );
        final crashed = await crashing.record(proposerRun('run-r'), proposals);
        expect(
          [for (final entry in crashed['raised']! as List<Object?>) (entry! as Map)['published']],
          ['pull_request', null],
        );
        final first = published.single.proposalId;

        published.clear();
        final report = await ImprovementRunCompletion(
          intake: ImprovementIntake(f.backend),
          publish: recordingPublish,
        ).record(proposerRun('run-r'), proposals);

        expect(report['repeated'], isTrue);
        final second = published.single;
        expect(second.proposalId, isNot(first));
        expect(second.content, 'name: b\n');
        final raised = (report['raised']! as List<Object?>).cast<Map<String, Object?>>();
        expect({for (final entry in raised) entry['proposal_id']}, {first, second.proposalId});
        expect(raised.every((entry) => entry['published'] == 'pull_request'), isTrue);
        expect(await f.proposals.listProposals(runId: 'run-r'), hasLength(2));
      });
    });

    test('a proposal whose publishing throws is reported unpublished and the next one still publishes', () async {
      await withStore((f) async {
        await f.completedSupply('run-previous', 'acme', DateTime.utc(2026, 10, 1));
        await supply(f, 'run-r', ['task-a', 'task-b']);
        final completion = ImprovementRunCompletion(
          intake: ImprovementIntake(f.backend),
          publish: (run, proposal, {content}) async {
            if (proposal.pattern == 'skills not read first') throw StateError('project store unavailable');
            return recordingPublish(run, proposal, content: content);
          },
        );

        final report = await completion.record(proposerRun('run-r'), [
          proposal('skills not read first', _skillPath, ['task-a', 'task-c', 'task-b']),
          proposal('plan before code', 'workflows/build.yaml', ['task-b', 'task-a', 'run-w'], content: 'name: b\n'),
        ]);

        final raised = {
          for (final entry in (report['raised']! as List<Object?>).cast<Map<String, Object?>>())
            entry['pattern']: entry,
        };
        final failed = raised['skills not read first']!;
        expect(failed['published'], isNull);
        expect(failed['detail'], contains('project store unavailable'));
        expect(raised['plan before code']!['published'], 'pull_request');
        expect(published.single.content, 'name: b\n');
        expect(await f.proposals.listProposals(runId: 'run-r'), hasLength(2));
        expect((await f.proposals.supplyFor('run-r'))?.completedAt, isNotNull);
        expect(await f.proposals.watermark('acme'), u);
      });
    });

    test(
      'a proposal whose publishing threw is dismissed as a rejection, and its pattern returns on 3 newer runs',
      () async {
        await withStore((f) async {
          final entry = proposal('skills not read first', _skillPath, ['task-a', 'task-c', 'task-b']);
          await supply(f, 'run-r', ['task-a', 'task-b']);
          final failed = await ImprovementRunCompletion(
            intake: ImprovementIntake(f.backend),
            publish: (run, proposal, {content}) async => throw StateError('project store unavailable'),
          ).record(proposerRun('run-r'), [entry]);
          final stuckId =
              ((failed['raised']! as List<Object?>).single! as Map<String, Object?>)['proposal_id']! as String;

          final inbox = ImprovementInbox(proposals: f.proposals, pullRequests: PrCreator());
          final dismissedAt = u.add(const Duration(days: 1));
          expect(await inbox.markApplied(stuckId, now: dismissedAt), ImprovementAction.notApplicable);
          expect(await inbox.markFiled(stuckId, now: dismissedAt), ImprovementAction.notApplicable);
          expect(await inbox.dismiss(stuckId, now: dismissedAt), ImprovementAction.done);
          final dismissed = (await f.proposals.getProposal(stuckId))!;
          expect(
            (dismissed.state, dismissed.kind, dismissed.resolvedAt),
            (ImprovementProposalState.rejected, null, dismissedAt),
          );

          // The next run cites the same runs, all older than the dismissal: no duplicate, and nothing counts yet.
          final completion = ImprovementRunCompletion(intake: ImprovementIntake(f.backend), publish: recordingPublish);
          await supply(f, 'run-n', ['task-a', 'task-b']);
          final next = await completion.record(proposerRun('run-n'), [entry]);
          expect(next['duplicates'], isEmpty);
          expect(next['raised'], isEmpty);
          expect(next['held_back'], [
            {
              'pattern': 'skills not read first',
              'target': {'kind': 'project_file', 'value': _skillPath},
              'count': 0,
              'since_rejection': dismissedAt.toIso8601String(),
            },
          ]);

          // Three citing runs newer than the dismissal raise it again, as a new proposal.
          final later = dismissedAt.add(const Duration(days: 1));
          await f.proposals.recordSupply(
            SignalSupply(
              runId: 'run-m',
              projectId: 'acme',
              readUntil: later,
              runs: {
                for (final id in ['task-x', 'task-y', 'task-z'])
                  id: CitedRun(id: id, kind: CitedRunKind.task, signalAt: later),
              },
              aliases: const {},
              readAt: later,
            ),
          );
          final again = await completion.record(proposerRun('run-m'), [
            proposal('skills not read first', _skillPath, ['task-x', 'task-y', 'task-z']),
          ]);
          final raised = (again['raised']! as List<Object?>).single! as Map<String, Object?>;
          expect(raised['proposal_id'], isNot(stuckId));
          expect(raised['published'], 'pull_request');
          expect(raised['cited_runs'], [
            for (final id in ['task-x', 'task-y', 'task-z']) {'id': id, 'kind': 'task'},
          ]);
          expect(again['held_back'], isEmpty);
        });
      },
    );

    test('a completion run again after its unpublished proposal was dismissed publishes nothing', () async {
      await withStore((f) async {
        final entry = proposal('skills not read first', _skillPath, ['task-a', 'task-c', 'task-b']);
        await supply(f, 'run-r', ['task-a', 'task-b']);
        final failed = await ImprovementRunCompletion(
          intake: ImprovementIntake(f.backend),
          publish: (run, proposal, {content}) async => throw StateError('project store unavailable'),
        ).record(proposerRun('run-r'), [entry]);
        final stuckId =
            ((failed['raised']! as List<Object?>).single! as Map<String, Object?>)['proposal_id']! as String;
        final inbox = ImprovementInbox(proposals: f.proposals, pullRequests: PrCreator());
        final dismissedAt = u.add(const Duration(days: 1));
        expect(await inbox.dismiss(stuckId, now: dismissedAt), ImprovementAction.done);

        final repeated = await ImprovementRunCompletion(
          intake: ImprovementIntake(f.backend),
          publish: recordingPublish,
        ).record(proposerRun('run-r'), [entry]);

        expect(published, isEmpty);
        expect(repeated['repeated'], isTrue);
        final raised = (repeated['raised']! as List<Object?>).single! as Map<String, Object?>;
        expect((raised['proposal_id'], raised['published'], raised['detail']), (stuckId, null, null));
        final dismissed = (await f.proposals.getProposal(stuckId))!;
        expect(
          (dismissed.state, dismissed.kind, dismissed.resolvedAt),
          (ImprovementProposalState.rejected, null, dismissedAt),
        );
      });
    });

    test('scenario S06: an intake that throws stores nothing and moves no watermark', () async {
      await withStore((f) async {
        await f.completedSupply('run-previous', 'acme', DateTime.utc(2026, 10, 1));
        await supply(f, 'run-r', ['task-a', 'task-b']);
        final completion = ImprovementRunCompletion(intake: ImprovementIntake(f.backend), publish: recordingPublish);
        await f.backend.execute('ALTER TABLE improvement_proposals RENAME TO improvement_proposals_away');
        try {
          await expectLater(
            completion.record(proposerRun('run-r'), [
              proposal('skills not read first', _skillPath, ['task-a', 'task-c', 'task-b']),
            ]),
            throwsA(anything),
          );
        } finally {
          await f.backend.execute('ALTER TABLE improvement_proposals_away RENAME TO improvement_proposals');
        }

        expect(await f.proposals.listProposals(projectId: 'acme'), isEmpty);
        expect(await f.proposals.watermark('acme'), DateTime.utc(2026, 10, 1));
        expect((await f.proposals.supplyFor('run-r'))?.completedAt, isNull);
        expect(published, isEmpty);
      });
    });
  });

  group('publisher', () {
    late Directory tempDir;
    late String projectDir;
    late String bareDir;
    late String baseRevision;
    late TaskService taskService;

    Future<String> git(String dir, List<String> args) async {
      final result = await Process.run('git', args, workingDirectory: dir);
      if (result.exitCode != 0) fail('git ${args.join(' ')} failed in $dir: ${result.stderr}');
      return (result.stdout as String).trim();
    }

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('improvement_publisher_test_');
      projectDir = p.join(tempDir.path, 'acme');
      bareDir = p.join(tempDir.path, 'remote.git');
      await git(tempDir.path, ['init', '--bare', '-b', 'main', bareDir]);
      Directory(projectDir).createSync();
      await git(projectDir, ['init', '-b', 'main']);
      await git(projectDir, ['config', 'user.name', 'Improvement Test']);
      await git(projectDir, ['config', 'user.email', 'improvement@test.local']);
      await git(projectDir, ['remote', 'add', 'origin', 'git@github.com:acme/acme.git']);
      File(p.join(projectDir, _skillPath))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('# Impl\n\nStart editing.\n');
      File(p.join(projectDir, '.claude', 'skills', 'impl', 'SKILL.md'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('# Impl\n');
      await git(projectDir, ['add', '.']);
      await git(projectDir, ['commit', '-m', 'initial']);
      baseRevision = await git(projectDir, ['rev-parse', 'HEAD']);
      await git(projectDir, ['push', bareDir, 'main']);
      File(p.join(projectDir, 'notes.txt')).writeAsStringSync('operator scratch\n');
      taskService = TaskService(InMemoryTaskRepository(), eventBus: EventBus());
    });

    tearDown(() async {
      await taskService.dispose();
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    Project acme({PrStrategy strategy = PrStrategy.githubPr}) => Project(
      id: 'acme',
      name: 'acme',
      remoteUrl: 'git@github.com:acme/acme.git',
      localPath: projectDir,
      defaultBranch: 'main',
      credentialsRef: 'github-acme',
      status: ProjectStatus.ready,
      pr: PrConfig(strategy: strategy),
      createdAt: u,
    );

    const credentials = CredentialsConfig(entries: {'github-acme': CredentialEntry.githubToken(token: 'ghp_test')});

    /// A completion over a real intake and a publisher that pushes to the bare remote and opens a fake pull request.
    ({ImprovementRunCompletion completion, FakePrCreator prs, _BareRemotePushService push}) compose(
      ImprovementFixtures f, {
      Project? project,
      CredentialsConfig credentials = credentials,
      PushResult? pushAnswer,
      String? baseUrl,
    }) {
      final projects = FakeProjectService(
        projects: [project ?? acme()],
        onResolveWorkflowBaseRef: (project, {requestedBranch}) async => 'main',
      );
      final prs = FakePrCreator(result: const PrCreated('https://github.com/acme/acme/pull/7'));
      final push = _BareRemotePushService(bareDir, answer: pushAnswer);
      final publisher = ImprovementPublisher(
        proposals: f.proposals,
        projectService: projects,
        credentials: credentials,
        baseUrl: baseUrl,
        publishBranch: ({required runId, required projectId, required branch, required pullRequest}) =>
            publishWorkflowBranchWithProjectAuth(
              runId: runId,
              projectId: projectId,
              branch: branch,
              pullRequestBase: null,
              projectService: projects,
              taskService: taskService,
              remotePushService: push,
              prCreator: prs,
              pullRequest: pullRequest,
            ),
      );
      return (
        completion: ImprovementRunCompletion(intake: ImprovementIntake(f.backend), publish: publisher.publish),
        prs: prs,
        push: push,
      );
    }

    Future<({String head, String branch, String status})> checkoutState() async => (
      head: await git(projectDir, ['rev-parse', 'HEAD']),
      branch: await git(projectDir, ['symbolic-ref', '--short', 'HEAD']),
      status: await git(projectDir, ['status', '--porcelain', '--untracked-files=all']),
    );

    Future<String> improveBranches(String dir) => git(dir, ['branch', '--list', 'dartclaw/improve/*']);

    for (final baseUrl in [null, 'https://claw.example.test/']) {
      test('scenario S01: a project proposal with 3 cited runs opens one pull request on its own branch '
          '(baseUrl ${baseUrl ?? 'unset'})', () async {
        await withStore((f) async {
          await supply(f, 'run-r', ['task-a', 'task-b']);
          final (:completion, :prs, :push) = compose(f, baseUrl: baseUrl);
          final before = await checkoutState();

          final report = await completion.record(proposerRun('run-r'), [
            proposal('skills not read first', _skillPath, ['task-a', 'run-w', 'task-b']),
          ]);

          final raised = (report['raised']! as List<Object?>).single! as Map<String, Object?>;
          final id = raised['proposal_id']! as String;
          final branch = 'dartclaw/improve/$id';
          expect(raised['published'], 'pull_request');
          expect(raised['url'], 'https://github.com/acme/acme/pull/7');
          final stored = (await f.proposals.getProposal(id))!;
          expect(stored.kind, ImprovementProposalKind.pullRequest);
          expect(stored.url, 'https://github.com/acme/acme/pull/7');

          final call = prs.calls.single;
          expect(call.branch, branch);
          expect(call.pullRequest!.title, 'Improve $_skillPath: skills not read first');
          final body = call.pullRequest!.body;
          expect(body, contains('## Problem\n\nThe implementer edits before reading the skills.'));
          expect(body, contains('## Fix\n\nRead the skills first.'));
          final base = baseUrl == null ? '' : 'https://claw.example.test';
          expect(body, contains('- [task task-a]($base/tasks/task-a)'));
          expect(body, contains('- [workflow run-w]($base/workflows/run-w)'));
          expect(body, contains('- [task task-b]($base/tasks/task-b)'));

          expect(push.pushed, [branch]);
          expect(await git(bareDir, ['rev-list', '--count', '$baseRevision..$branch']), '1');
          expect(await git(bareDir, ['rev-parse', '$branch^']), baseRevision);
          expect(await git(bareDir, ['diff', '--name-only', baseRevision, branch]), _skillPath);
          expect(await git(bareDir, ['show', '$branch:$_skillPath']), _newSkill.trim());

          expect(await checkoutState(), before);
          expect(await improveBranches(projectDir), isEmpty);

          final again = await completion.record(proposerRun('run-r'), [
            proposal('skills not read first', _skillPath, ['task-a', 'run-w', 'task-b']),
          ]);
          expect(again['repeated'], isTrue);
          expect(prs.callCount, 1, reason: 'an already published proposal opens no second pull request');
          expect(push.pushed, hasLength(1));
        });
      });
    }

    test('scenario S02: an AndThen-skill proposal becomes an issue draft and nothing leaves the machine', () async {
      await withStore((f) async {
        await supply(f, 'run-r', ['task-a', 'task-b']);
        final (:completion, :prs, :push) = compose(f);

        final report = await completion.record(proposerRun('run-r'), [
          proposal(
            'skills not read first',
            'andthen:exec-plan',
            ['task-a', 'task-c', 'task-b'],
            kind: 'andthen_skill',
            content: null,
          ),
        ]);

        final raised = (report['raised']! as List<Object?>).single! as Map<String, Object?>;
        expect(raised['published'], 'issue_draft');
        final stored = (await f.proposals.getProposal(raised['proposal_id']! as String))!;
        expect(stored.kind, ImprovementProposalKind.issueDraft);
        final lines = stored.draftBody!.split('\n');
        expect(lines.first, 'Improve andthen:exec-plan: skills not read first');
        expect(stored.draftBody, contains('## Problem\n\nThe implementer edits before reading the skills.'));
        expect(stored.draftBody, contains('## Fix\n\nRead the skills first.'));
        expect(stored.draftBody, contains('## Skill\n\n`andthen:exec-plan`'));
        expect(stored.draftBody, contains('- [workflow run-w](/workflows/run-w)'));
        expect(prs.calls, isEmpty);
        expect(push.pushed, isEmpty);
        expect(await improveBranches(projectDir), isEmpty);
      });
    });

    for (final (name, reason, target, strategy, withCredential, pushAnswer) in [
      ('a held path', ImprovementDraftReason.heldPath, '.claude/skills/impl/SKILL.md', PrStrategy.githubPr, true, null),
      (
        'a workflow definition',
        ImprovementDraftReason.heldPath,
        'workflows/build.yaml',
        PrStrategy.githubPr,
        true,
        null,
      ),
      ('a branch-only project', ImprovementDraftReason.noPrStrategy, _skillPath, PrStrategy.branchOnly, true, null),
      ('a missing credential', ImprovementDraftReason.credentialUnusable, _skillPath, PrStrategy.githubPr, false, null),
      (
        'a push the remote rejects',
        ImprovementDraftReason.publishFailed,
        _skillPath,
        PrStrategy.githubPr,
        true,
        const PushRejected('protected branch hook declined'),
      ),
    ]) {
      test('scenario S03: $name becomes a patch draft and publishing does not throw', () async {
        await withStore((f) async {
          await supply(f, 'run-r', ['task-a', 'task-b']);
          final (:completion, :prs, :push) = compose(
            f,
            project: acme(strategy: strategy),
            credentials: withCredential ? credentials : const CredentialsConfig(),
            pushAnswer: pushAnswer,
          );
          final before = await checkoutState();

          final report = await completion.record(proposerRun('run-r'), [
            proposal('skills not read first', target, ['task-a', 'task-c', 'task-b']),
          ]);

          final raised = (report['raised']! as List<Object?>).single! as Map<String, Object?>;
          expect(raised['published'], 'patch_draft');
          expect(raised['draft_reason'], reason.wireName);
          expect(raised.containsKey('url'), isFalse);
          final stored = (await f.proposals.getProposal(raised['proposal_id']! as String))!;
          expect(stored.kind, ImprovementProposalKind.patchDraft);
          final body = stored.draftBody!;
          expect(body.split('\n').first, 'Improve $target: skills not read first');
          expect(body, contains('## Problem'));
          expect(body, contains('## Fix'));
          expect(body, contains('- [workflow run-w](/workflows/run-w)'));
          expect(body, contains('## Not published'));
          expect(body, contains('(`${reason.wireName}`)'));

          final diff = RegExp(r'```diff\n([\s\S]*?)```').firstMatch(body)!.group(1)!;
          final patchFile = File(p.join(tempDir.path, 'proposal.patch'))..writeAsStringSync(diff);
          final apply = await Process.run('git', ['apply', '--check', patchFile.path], workingDirectory: projectDir);
          expect(apply.exitCode, 0, reason: '${apply.stderr}');

          expect(prs.calls, isEmpty);
          if (reason == ImprovementDraftReason.publishFailed) {
            expect(push.attempts, 1);
          } else {
            expect(push.attempts, 0);
          }
          expect(push.pushed, isEmpty);
          expect(await git(bareDir, ['branch', '--list', 'dartclaw/improve/*']), isEmpty);
          expect(await improveBranches(projectDir), isEmpty);
          expect(await checkoutState(), before);
        });
      });
    }
  });
}

/// Pushes to a local bare repository in place of the GitHub remote, or answers [answer] without pushing.
final class _BareRemotePushService extends RemotePushService {
  new(this._bareDir, {PushResult? answer}) : _answer = answer;

  final String _bareDir;
  final PushResult? _answer;
  final pushed = <String>[];
  var attempts = 0;

  @override
  Future<String> workflowPushDestination(Project project) async => _bareDir;

  @override
  Future<ProcessResult> fetchTrackingRef({required Project project, required String branch}) => Process.run('git', [
    'fetch',
    _bareDir,
    '+refs/heads/$branch:refs/remotes/origin/$branch',
  ], workingDirectory: project.localPath);

  @override
  Future<PushResult> push({
    required Project project,
    required String branch,
    String? sourceRevision,
    String? expectedDestination,
  }) async {
    attempts++;
    if (_answer case final answer?) return answer;
    final result = await Process.run('git', [
      'push',
      _bareDir,
      '$sourceRevision:refs/heads/$branch',
    ], workingDirectory: project.localPath);
    if (result.exitCode != 0) return PushError('${result.stderr}');
    pushed.add(branch);
    return const PushSuccess();
  }
}
