import 'dart:async';
import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:test/test.dart';

import 'database_backend_contract.dart';

void improvementProposalContractGroup(ContractBackend Function() current) {
  group('[contract:repository.improvement_proposal] production repository', () {
    final day1 = DateTime.utc(2026, 9, 1, 10);
    final day2 = DateTime.utc(2026, 9, 2, 10);
    final day3 = DateTime.utc(2026, 9, 3, 10);
    const skillFile = ProposalTarget(kind: ProposalTargetKind.projectFile, value: '.agents/skills/impl/SKILL.md');
    const andthenSkill = ProposalTarget(kind: ProposalTargetKind.andthenSkill, value: 'andthen:exec-plan');

    ImprovementProposalRepository repository() => ImprovementProposalRepository(current().backend);

    CitedRun run(String id, {CitedRunKind kind = CitedRunKind.task, DateTime? at}) =>
        CitedRun(id: id, kind: kind, signalAt: at ?? day1);

    ImprovementProposal proposal(
      String id, {
      String projectId = 'acme',
      String runId = 'run-r',
      String pattern = 'skills not read first',
      ProposalTarget target = skillFile,
      ImprovementProposalState state = ImprovementProposalState.open,
      DateTime? createdAt,
    }) => ImprovementProposal(
      id: id,
      projectId: projectId,
      runId: runId,
      pattern: pattern,
      problem: 'The implementer edits before reading the project skills.',
      fix: 'Read .agents/skills first.',
      target: target,
      citedRuns: [
        run('a'),
        run('w', kind: CitedRunKind.workflow),
        run('b'),
      ],
      evidenceCount: 3,
      state: state,
      createdAt: createdAt ?? day1,
    );

    test(
      'round-trips every field of a proposal, a held-back pattern and a supply, reading times back in UTC',
      () async {
        final store = repository();
        final full = ImprovementProposal(
          id: 'p-full',
          projectId: 'acme',
          runId: 'run-r',
          pattern: 'skills not read first',
          problem: 'Edits start before the skills are read.',
          fix: 'Name the skills in the implement prompt.',
          target: skillFile,
          citedRuns: [
            CitedRun(id: 'a', kind: CitedRunKind.task, signalAt: DateTime.parse('2026-09-01T12:00:00.123456+02:00')),
            run('w', kind: CitedRunKind.workflow, at: day2),
          ],
          evidenceCount: 3,
          kind: ImprovementProposalKind.pullRequest,
          url: 'https://github.com/acme/app/pull/7',
          draftBody: 'body',
          state: ImprovementProposalState.approved,
          remoteStatus: 'merged',
          stateRefreshedAt: DateTime.parse('2026-09-03T12:00:00+02:00'),
          createdAt: DateTime.parse('2026-09-01T13:00:00.5+02:00'),
          resolvedAt: day3,
        );
        await store.insertProposal(full);
        expect(_proposalFields((await store.getProposal('p-full'))!), _proposalFields(full));
        final read = (await store.getProposal('p-full'))!;
        final times = [
          read.createdAt,
          read.stateRefreshedAt!,
          read.resolvedAt!,
          ...read.citedRuns.map((r) => r.signalAt),
        ];
        expect(times.map((time) => time.isUtc), everyElement(isTrue));
        expect(read.citedRuns.first.signalAt, DateTime.utc(2026, 9, 1, 10, 0, 0, 123, 456));
        expect(read.stateSource, 'github');
        expect(await store.getProposal('missing'), isNull);

        final held = HeldBackPattern(
          projectId: 'acme',
          pattern: 'skills not read first',
          target: skillFile,
          problem: 'Edits start first.',
          citedRuns: [
            run('a'),
            run('b', at: day2),
          ],
          lastRejectedAt: DateTime.parse('2026-08-30T08:00:00+02:00'),
          updatedAt: DateTime.parse('2026-09-02T08:00:00+02:00'),
        );
        await store.upsertHeldPattern(held);
        expect(
          _heldFields(
            (await store.heldPattern(projectId: 'acme', pattern: 'skills not read first', target: skillFile))!,
          ),
          _heldFields(held),
        );

        final supply = SignalSupply(
          runId: 'run-r',
          projectId: 'acme',
          readUntil: DateTime.parse('2026-09-03T12:00:00+02:00'),
          runs: {
            'a': run('a'),
            'w': run('w', kind: CitedRunKind.workflow, at: day2),
          },
          aliases: const {'c': 'w'},
          readAt: DateTime.parse('2026-09-03T12:00:01+02:00'),
        );
        await store.recordSupply(supply);
        expect(_supplyFields((await store.supplyFor('run-r'))!), _supplyFields(supply));
        expect(await store.supplyFor('missing'), isNull);
      },
    );

    test('lists newest first with the id tie-break, filtered by project, states and run, paged', () async {
      final store = repository();
      for (final row in [
        proposal('p1', createdAt: day1),
        proposal('p2', createdAt: day2, state: ImprovementProposalState.rejected),
        proposal('p3', createdAt: day2, runId: 'run-s'),
        proposal('p4', createdAt: day3, projectId: 'beta'),
        proposal('p5', createdAt: day3, state: ImprovementProposalState.approved),
      ]) {
        await store.insertProposal(row);
      }
      Future<List<String>> ids({
        String? projectId,
        Set<ImprovementProposalState>? states,
        String? runId,
        int limit = 100,
        int offset = 0,
      }) async => (await store.listProposals(
        projectId: projectId,
        states: states,
        runId: runId,
        limit: limit,
        offset: offset,
      )).map((row) => row.id).toList();

      expect(await ids(), ['p5', 'p4', 'p3', 'p2', 'p1']);
      expect(await ids(projectId: 'acme'), ['p5', 'p3', 'p2', 'p1']);
      expect(await ids(states: {ImprovementProposalState.open}), ['p4', 'p3', 'p1']);
      expect(await ids(states: {ImprovementProposalState.approved, ImprovementProposalState.rejected}), ['p5', 'p2']);
      expect(await ids(states: const {}), isEmpty);
      expect(await ids(runId: 'run-s'), ['p3']);
      expect(await ids(projectId: 'acme', states: {ImprovementProposalState.open}, runId: 'run-r'), ['p1']);
      expect(await ids(limit: 2, offset: 1), ['p4', 'p3']);
      expect(await ids(limit: 2, offset: 5), isEmpty);
    });

    test('finds the open proposal through the normalized pattern and target', () async {
      final store = repository();
      await store.insertProposal(proposal('open'));
      await store.insertProposal(
        proposal('resolved', pattern: 'tests skipped', state: ImprovementProposalState.rejected),
      );
      await store.insertProposal(proposal('other-project', projectId: 'beta', pattern: 'tests skipped'));

      final found = await store.findOpenProposal(
        projectId: 'acme',
        pattern: '  Skills  not read FIRST ',
        target: const ProposalTarget(kind: ProposalTargetKind.projectFile, value: './.Agents/skills/impl/SKILL.md'),
      );
      expect(found?.id, 'open');
      expect(
        await store.findOpenProposal(projectId: 'acme', pattern: 'skills not read first', target: andthenSkill),
        isNull,
      );
      expect(await store.findOpenProposal(projectId: 'acme', pattern: 'tests skipped', target: skillFile), isNull);
      expect(
        await store.findOpenProposal(projectId: 'gamma', pattern: 'skills not read first', target: skillFile),
        isNull,
      );
    });

    test('a proposal records its publication once, and its resolution once', () async {
      final store = repository();
      await store.insertProposal(proposal('first'));
      await store.insertProposal(proposal('second', pattern: 'tests skipped'));
      await store.insertProposal(proposal('issue', pattern: 'plan unread', target: andthenSkill));

      expect(await store.setPullRequest('first', url: 'https://github.com/acme/app/pull/1'), isTrue);
      expect(await store.setPullRequest('first', url: 'https://github.com/acme/app/pull/2'), isFalse);
      expect(await store.setDraft('first', kind: ImprovementProposalKind.patchDraft, body: 'patch'), isFalse);
      expect(
        () => store.setDraft('second', kind: ImprovementProposalKind.pullRequest, body: 'x'),
        throwsA(isA<ArgumentError>()),
      );
      expect(await store.setDraft('second', kind: ImprovementProposalKind.patchDraft, body: 'diff --git a b'), isTrue);
      expect(await store.setDraft('issue', kind: ImprovementProposalKind.issueDraft, body: 'Issue body'), isTrue);
      expect(await store.setPullRequest('missing', url: 'https://github.com/acme/app/pull/3'), isFalse);

      // A pull request's resolver is GitHub; a draft's is the operator.
      expect(
        await store.recordPullRequestState('second', remoteStatus: 'merged', state: .approved, refreshedAt: day2),
        isFalse,
      );
      expect(await store.resolveDraft('first', state: .rejected, at: day2), isFalse);
      expect(await store.resolveDraft('second', state: .approved, at: day2, issueUrl: 'https://x/1'), isFalse);
      expect(() => store.resolveDraft('second', state: .open, at: day2), throwsA(isA<ArgumentError>()));

      expect(
        await store.recordPullRequestState('first', remoteStatus: 'open', state: .open, refreshedAt: day1),
        isTrue,
      );
      final refreshed = (await store.getProposal('first'))!;
      expect(
        (refreshed.state, refreshed.remoteStatus, refreshed.stateRefreshedAt, refreshed.resolvedAt),
        (ImprovementProposalState.open, 'open', day1, null),
      );
      expect(
        await store.recordPullRequestState('first', remoteStatus: 'merged', state: .approved, refreshedAt: day2),
        isTrue,
      );
      expect(await store.resolveDraft('second', state: .rejected, at: day3), isTrue);
      expect(
        await store.recordPullRequestState('first', remoteStatus: 'closed', state: .rejected, refreshedAt: day3),
        isFalse,
      );
      expect(await store.resolveDraft('second', state: .approved, at: day3), isFalse);
      await store.insertProposal(proposal('resolved', pattern: 'resolved', state: ImprovementProposalState.approved));
      expect(await store.setPullRequest('resolved', url: 'https://github.com/acme/app/pull/4'), isFalse);

      final first = (await store.getProposal('first'))!;
      expect(
        (first.kind, first.url, first.state, first.stateSource, first.remoteStatus, first.stateRefreshedAt),
        (
          ImprovementProposalKind.pullRequest,
          'https://github.com/acme/app/pull/1',
          ImprovementProposalState.approved,
          'github',
          'merged',
          day2,
        ),
      );
      expect(first.resolvedAt, day2);
      final second = (await store.getProposal('second'))!;
      expect(
        (second.kind, second.draftBody, second.state, second.stateSource, second.resolvedAt),
        (ImprovementProposalKind.patchDraft, 'diff --git a b', ImprovementProposalState.rejected, 'operator', day3),
      );
      final rejection = await store.heldPattern(projectId: 'acme', pattern: 'tests skipped', target: skillFile);
      expect(rejection?.lastRejectedAt, day3);
      expect(rejection?.citedRuns, isEmpty);

      expect(
        await store.resolveDraft('issue', state: .approved, at: day3, issueUrl: 'https://github.com/x/y/issues/9'),
        isTrue,
      );
      final issue = (await store.getProposal('issue'))!;
      expect(
        (issue.state, issue.url, issue.resolvedAt, issue.stateSource),
        (ImprovementProposalState.approved, 'https://github.com/x/y/issues/9', day3, 'operator'),
      );
    });

    test('a rejection sets an existing held-back record\'s rejection time and keeps its runs', () async {
      final store = repository();
      await store.upsertHeldPattern(
        HeldBackPattern(
          projectId: 'acme',
          pattern: 'skills not read first',
          target: skillFile,
          problem: 'held wording',
          citedRuns: [run('a')],
          updatedAt: day1,
        ),
      );
      await store.insertProposal(proposal('p'));
      await store.setDraft('p', kind: ImprovementProposalKind.patchDraft, body: 'patch');
      expect(await store.resolveDraft('p', state: .rejected, at: day2), isTrue);

      final held = await store.listHeldPatterns('acme');
      expect(
        held.map((row) => (row.pattern, row.problem, row.citedRuns.map((r) => r.id).join(','), row.lastRejectedAt)),
        [('skills not read first', 'held wording', 'a', day2)],
      );
      expect(await store.listHeldPatterns('beta'), isEmpty);
    });

    test('an unpublished proposal can be rejected, never approved, and its rejection sets the pattern time', () async {
      final store = repository();
      await store.insertProposal(proposal('unpublished'));
      await store.insertProposal(proposal('draft', pattern: 'draft'));
      await store.setDraft('draft', kind: ImprovementProposalKind.issueDraft, body: 'Issue body');

      expect(await store.resolveDraft('unpublished', state: .approved, at: day2), isFalse);
      expect(await store.rejectUnpublished('draft', at: day2), isFalse);
      expect(await store.rejectUnpublished('missing', at: day2), isFalse);
      expect(await store.rejectUnpublished('unpublished', at: day2), isTrue);
      expect(await store.rejectUnpublished('unpublished', at: day3), isFalse);

      final rejected = (await store.getProposal('unpublished'))!;
      expect((rejected.state, rejected.kind, rejected.resolvedAt), (ImprovementProposalState.rejected, null, day2));
      final held = await store.heldPattern(projectId: 'acme', pattern: 'skills not read first', target: skillFile);
      expect(held?.lastRejectedAt, day2);
      expect((await store.getProposal('draft'))!.state, ImprovementProposalState.open);
    });

    test('a rejection that loses a race to a concurrent publish changes nothing', () async {
      final backend = current().backend;
      final store = repository();
      await store.insertProposal(proposal('racing'));
      final published = Completer<void>();
      final commit = Completer<void>();
      // The publish holds the row's lock uncommitted, so the rejection reads the row as unpublished and its write waits.
      final publish = backend.transaction((tx) async {
        expect(
          await ImprovementProposalRepository(tx).setPullRequest('racing', url: 'https://github.com/x/y/pull/1'),
          isTrue,
        );
        published.complete();
        await commit.future;
      });
      await published.future;
      final reject = store.rejectUnpublished('racing', at: day2);
      for (var attempt = 0; ; attempt++) {
        final waiting = await backend.query(
          "SELECT 1 FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND datname = current_database() "
          "AND query LIKE '%UPDATE improvement_proposals%'",
        );
        if (waiting.isNotEmpty) break;
        if (attempt == 200) fail('the rejection never waited on the publish');
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      commit.complete();
      await publish;

      expect(await reject, isFalse);
      final stored = (await store.getProposal('racing'))!;
      expect(
        (stored.state, stored.kind, stored.resolvedAt),
        (ImprovementProposalState.open, ImprovementProposalKind.pullRequest, null),
      );
      expect(await store.heldPattern(projectId: 'acme', pattern: 'skills not read first', target: skillFile), isNull);
    });

    test('held-back records upsert by their normalized pattern and target, and delete', () async {
      final store = repository();
      await store.upsertHeldPattern(
        HeldBackPattern(
          projectId: 'acme',
          pattern: 'skills not read first',
          target: skillFile,
          problem: 'first wording',
          citedRuns: [run('a')],
          updatedAt: day1,
        ),
      );
      await store.upsertHeldPattern(
        HeldBackPattern(
          projectId: 'acme',
          pattern: 'Skills  not read FIRST',
          target: const ProposalTarget(kind: ProposalTargetKind.projectFile, value: './.agents/skills/impl/SKILL.md'),
          problem: 'second wording',
          citedRuns: [run('a'), run('b')],
          updatedAt: day2,
        ),
      );
      await store.upsertHeldPattern(
        HeldBackPattern(projectId: 'acme', pattern: 'skills not read first', target: andthenSkill, updatedAt: day1),
      );

      final held = await store.listHeldPatterns('acme');
      expect(held.map((row) => (row.pattern, row.target.kind, row.problem, row.citedRuns.length)), [
        ('skills not read first', ProposalTargetKind.projectFile, 'second wording', 2),
        ('skills not read first', ProposalTargetKind.andthenSkill, '', 0),
      ]);

      await store.deleteHeldPattern(projectId: 'acme', pattern: 'SKILLS not read first', target: skillFile);
      expect((await store.listHeldPatterns('acme')).map((row) => row.target.kind), [ProposalTargetKind.andthenSkill]);
    });

    test('a repeat supply unions runs and aliases; the watermark reads completed supplies only', () async {
      final store = repository();
      expect(await store.watermark('acme'), isNull);
      await store.recordSupply(
        SignalSupply(
          runId: 'r1',
          projectId: 'acme',
          readUntil: day2,
          runs: {
            'a': run('a', at: day1),
            'w': run('w', kind: CitedRunKind.workflow, at: day1),
          },
          aliases: const {'c': 'w'},
          readAt: day2,
        ),
      );
      await store.recordSupply(
        SignalSupply(
          runId: 'r1',
          projectId: 'acme',
          readUntil: day1,
          runs: {
            'a': run('a', at: day2),
            'b': run('b', at: day1),
          },
          aliases: const {'d': 'w'},
          readAt: day3,
        ),
      );
      final merged = (await store.supplyFor('r1'))!;
      expect({for (final run in merged.runs.values) run.id: run.signalAt}, {'a': day2, 'w': day1, 'b': day1});
      expect(merged.aliases, {'c': 'w', 'd': 'w'});
      expect((merged.readUntil, merged.readAt, merged.completedAt), (day2, day3, null));
      expect(await store.watermark('acme'), isNull);

      expect(await store.completeSupply('r1', day3), isTrue);
      expect(await store.completeSupply('r1', day3), isFalse);
      expect(await store.completeSupply('missing', day3), isFalse);
      expect(await store.watermark('acme'), day2);

      await store.recordSupply(
        SignalSupply(runId: 'r2', projectId: 'acme', readUntil: day3, runs: const {}, readAt: day3),
      );
      await store.recordSupply(
        SignalSupply(runId: 'r3', projectId: 'beta', readUntil: day3, runs: const {}, readAt: day3),
      );
      await store.completeSupply('r3', day3);
      expect(await store.watermark('acme'), day2);
      expect(await store.watermark('beta'), day3);
    });
  });
}

/// Every [ImprovementProposal] field, so a comparison names the one that differs.
Object _proposalFields(ImprovementProposal proposal) => (
  proposal.id,
  proposal.projectId,
  proposal.runId,
  proposal.pattern,
  proposal.problem,
  proposal.fix,
  jsonEncode(proposal.target.toJson()),
  jsonEncode([for (final run in proposal.citedRuns) run.toJson()]),
  proposal.evidenceCount,
  proposal.kind,
  proposal.url,
  proposal.draftBody,
  proposal.state,
  proposal.remoteStatus,
  proposal.stateRefreshedAt,
  proposal.createdAt,
  proposal.resolvedAt,
);

Object _heldFields(HeldBackPattern pattern) => (
  pattern.projectId,
  pattern.pattern,
  jsonEncode(pattern.target.toJson()),
  pattern.problem,
  jsonEncode([for (final run in pattern.citedRuns) run.toJson()]),
  pattern.lastRejectedAt,
  pattern.updatedAt,
);

Object _supplyFields(SignalSupply supply) => (
  supply.runId,
  supply.projectId,
  supply.readUntil,
  jsonEncode({for (final run in supply.runs.values) run.id: run.toJson()}),
  jsonEncode(supply.aliases),
  supply.readAt,
  supply.completedAt,
);
