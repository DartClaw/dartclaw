@Tags(['integration'])
library;

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show
        ImprovementIntake,
        ImprovementIntakeReport,
        ProposalCandidate,
        ProposalDuplicate,
        ProposalHeldBack,
        ProposalRaised,
        ProposalRefusal,
        ProposalRefused;
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/failing_database_backend.dart';
import '../../../dartclaw_core/test/storage/postgres_live_support.dart';
import 'improvement_fixtures.dart';

const _pattern = 'skills not read first';
const _otherTarget = ProposalTarget(kind: ProposalTargetKind.andthenSkill, value: 'andthen:exec-plan');

void main() {
  final u = DateTime.utc(2026, 10, 2, 12);
  final now = DateTime.utc(2026, 10, 2, 13);

  Future<void> withStore(Future<void> Function(ImprovementFixtures f, ImprovementIntake intake) body) =>
      withPostgresBackend((backend, _) async {
        await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
        await body(ImprovementFixtures(backend), ImprovementIntake(backend));
      });

  CitedRun task(String id, [DateTime? at]) => CitedRun(id: id, kind: CitedRunKind.task, signalAt: at ?? u);
  CitedRun workflow(String id, [DateTime? at]) => CitedRun(id: id, kind: CitedRunKind.workflow, signalAt: at ?? u);

  Future<void> supply(
    ImprovementFixtures f,
    String runId,
    List<CitedRun> runs, {
    Map<String, String> aliases = const {},
    DateTime? until,
  }) => f.proposals.recordSupply(
    SignalSupply(
      runId: runId,
      projectId: 'acme',
      readUntil: until ?? u,
      runs: {for (final run in runs) run.id: run},
      aliases: aliases,
      readAt: until ?? u,
    ),
  );

  ProposalCandidate candidate(
    List<String> cited, {
    String pattern = _pattern,
    ProposalTarget target = skillFile,
    String fix = 'Read .agents/skills before the first edit.',
  }) => ProposalCandidate(
    pattern: pattern,
    problem: 'The implementer edits before reading the skills.',
    fix: fix,
    target: target,
    citedRunIds: cited,
  );

  String ids(Iterable<CitedRun> runs) => [for (final run in runs) run.id].join(',');

  test('scenario S05: three distinct supplied runs raise one proposal, and completion moves the watermark', () async {
    await withStore((f, intake) async {
      await f.task('task-a', project: 'acme');
      await supply(f, 'run-r', [task('task-a'), workflow('run-w'), task('task-b')], aliases: {'task-c': 'run-w'});

      final report = await intake.accept(
        runId: 'run-r',
        candidates: [
          candidate(['task-a', 'task-c', 'task-b']),
        ],
        now: now,
      );

      expect((report.runId, report.projectId, report.repeated), ('run-r', 'acme', false));
      final raised = report.outcomes.single as ProposalRaised;
      expect(raised.candidateIndex, 0);
      final stored = await f.proposals.listProposals();
      expect(stored, hasLength(1));
      final proposal = stored.single;
      expect(raised.proposal.id, proposal.id);
      expect(
        (proposal.projectId, proposal.runId, proposal.pattern, proposal.state, proposal.evidenceCount, proposal.kind),
        ('acme', 'run-r', _pattern, ImprovementProposalState.open, 3, null),
      );
      expect((proposal.url, proposal.draftBody, proposal.createdAt), (null, null, now));
      expect(
        [for (final run in proposal.citedRuns) (run.id, run.kind)],
        [('task-a', CitedRunKind.task), ('run-w', CitedRunKind.workflow), ('task-b', CitedRunKind.task)],
      );
      expect(await f.proposals.watermark('acme'), u);

      await f.tasks.delete('task-a');
      expect(ids((await f.proposals.getProposal(proposal.id))!.citedRuns), 'task-a,run-w,task-b');

      final repeat = await intake.accept(
        runId: 'run-r',
        candidates: [
          candidate(['task-a', 'task-c', 'task-b']),
        ],
      );
      expect(repeat.repeated, isTrue);
      expect(
        [for (final outcome in repeat.outcomes) ((outcome as ProposalRaised).proposal.id, outcome.candidateIndex)],
        [(proposal.id, null)],
      );
      expect(await f.proposals.listProposals(), hasLength(1));
    });
  });

  test(
    'scenario S06: fabricated, repeated and too-few citations raise nothing; only the under-3 one is held',
    () async {
      await withStore((f, intake) async {
        await supply(f, 'run-r', [task('task-a'), workflow('run-w'), task('task-b')], aliases: {'task-c': 'run-w'});

        final report = await intake.accept(
          runId: 'run-r',
          candidates: [
            candidate(['task-a', 'run-w', 'run-x'], pattern: 'fabricated'),
            candidate(['task-a', 'task-a', 'task-b'], pattern: 'repeated'),
            candidate(['task-a', 'run-w', 'task-c'], pattern: 'child and parent'),
            candidate(['task-a', 'task-b'], pattern: 'too few'),
            candidate(['task-a', 'run-w', 'task-b'], pattern: 'no fix', fix: '  '),
          ],
          now: now,
        );

        expect(await f.proposals.listProposals(), isEmpty);
        expect(
          [
            for (final outcome in report.outcomes)
              switch (outcome) {
                ProposalRefused(:final reason, :final detail) => (outcome.candidateIndex, reason, detail),
                ProposalHeldBack(:final pattern, :final count) => (outcome.candidateIndex, pattern, count),
                _ => outcome,
              },
          ],
          [
            (0, ProposalRefusal.notSupplied, 'Not supplied: run-x'),
            (1, ProposalRefusal.notDistinct, 'Run task-a is cited twice'),
            (2, ProposalRefusal.notDistinct, 'Task task-c is run run-w, cited twice'),
            (3, 'too few', 2),
            (4, ProposalRefusal.invalid, 'Empty fix'),
          ],
        );
        final held = await f.proposals.listHeldPatterns('acme');
        expect([for (final row in held) (row.pattern, ids(row.citedRuns))], [('too few', 'task-a,task-b')]);
      });
    },
  );

  test('scenario S07: a held-back pattern reaches 3 across runs, matched in other words', () async {
    await withStore((f, intake) async {
      await f.proposals.upsertHeldPattern(
        HeldBackPattern(
          projectId: 'acme',
          pattern: _pattern,
          target: skillFile,
          problem: 'earlier wording',
          citedRuns: [task('task-a'), task('task-b')],
          updatedAt: u,
        ),
      );
      await supply(f, 'run-later', [task('task-e')]);

      final report = await intake.accept(
        runId: 'run-later',
        candidates: [
          candidate(['task-e'], pattern: 'Skills  not read FIRST'),
          candidate(['task-e'], pattern: 'Skills  not read FIRST', target: _otherTarget),
        ],
        now: now,
      );

      final raised = report.outcomes.first as ProposalRaised;
      expect((ids(raised.proposal.citedRuns), raised.proposal.evidenceCount), ('task-a,task-b,task-e', 3));
      expect(raised.proposal.pattern, _pattern);
      final heldBack = report.outcomes.last as ProposalHeldBack;
      expect((heldBack.candidateIndex, heldBack.count, heldBack.target.kind), (1, 1, ProposalTargetKind.andthenSkill));
      final held = await f.proposals.listHeldPatterns('acme');
      expect(
        [for (final row in held) (row.target.kind, ids(row.citedRuns))],
        [(ProposalTargetKind.andthenSkill, 'task-e')],
      );
    });
  });

  test('scenario S08: an open proposal blocks a duplicate and the report lists the new citing runs', () async {
    await withStore((f, intake) async {
      await supply(f, 'run-first', [task('task-a'), task('task-b'), task('task-c')]);
      await intake.accept(
        runId: 'run-first',
        candidates: [
          candidate(['task-a', 'task-b', 'task-c']),
        ],
        now: now,
      );
      final open = (await f.proposals.listProposals()).single;
      await supply(f, 'run-later', [task('task-a'), task('task-n1'), task('task-n2'), task('task-n3')]);

      final report = await intake.accept(
        runId: 'run-later',
        candidates: [
          candidate(['task-n1', 'task-n2', 'task-n3']),
          candidate(['task-a', 'task-n1', 'task-n2', 'task-n3'], pattern: 'SKILLS not read first'),
        ],
        now: now,
      );

      expect(await f.proposals.listProposals(), hasLength(1));
      expect(
        [
          for (final outcome in report.outcomes.cast<ProposalDuplicate>())
            (outcome.candidateIndex, outcome.openProposalId, ids(outcome.newCitingRuns)),
        ],
        [(0, open.id, 'task-n1,task-n2,task-n3'), (1, open.id, 'task-n1,task-n2,task-n3')],
      );
      expect(ids((await f.proposals.getProposal(open.id))!.citedRuns), 'task-a,task-b,task-c');
      expect(await f.proposals.listHeldPatterns('acme'), isEmpty);
    });
  });

  test('scenario S09: a rejected pattern counts only runs newer than the rejection', () async {
    await withStore((f, intake) async {
      final rejectedAt = DateTime.utc(2026, 10, 1);
      final before = rejectedAt.subtract(const Duration(hours: 1));
      final after = rejectedAt.add(const Duration(hours: 1));
      await supply(f, 'run-first', [task('task-a', before), task('task-b', before), task('task-c', before)]);
      await intake.accept(
        runId: 'run-first',
        candidates: [
          candidate(['task-a', 'task-b', 'task-c']),
        ],
        now: before,
      );
      final rejected = (await f.proposals.listProposals()).single;
      await f.proposals.setDraft(rejected.id, kind: ImprovementProposalKind.patchDraft, body: 'patch');
      await f.proposals.resolveDraft(rejected.id, state: ImprovementProposalState.rejected, at: rejectedAt);

      await supply(f, 'run-second', [
        task('task-a', before),
        task('task-b', before),
        task('task-n1', after),
        task('task-n2', after),
      ]);
      final second = await intake.accept(
        runId: 'run-second',
        candidates: [
          candidate(['task-a', 'task-b', 'task-n1', 'task-n2']),
        ],
        now: now,
      );
      final heldBack = second.outcomes.single as ProposalHeldBack;
      expect((heldBack.count, heldBack.sinceRejection), (2, rejectedAt));

      await supply(f, 'run-third', [task('task-n3', after)]);
      final third = await intake.accept(
        runId: 'run-third',
        candidates: [
          candidate(['task-n3']),
        ],
        now: now,
      );
      final raised = third.outcomes.single as ProposalRaised;
      expect((ids(raised.proposal.citedRuns), raised.proposal.evidenceCount), ('task-n1,task-n2,task-n3', 3));
      expect(await f.proposals.listHeldPatterns('acme'), isEmpty);
    });
  });

  test('scenario S10: only a completed intake moves the watermark, once', () async {
    await withStore((f, intake) async {
      final previous = DateTime.utc(2026, 9, 30);
      await f.completedSupply('run-previous', 'acme', previous);
      await supply(f, 'run-r1', [task('task-a')], until: DateTime.utc(2026, 10, 1));
      expect(await f.proposals.watermark('acme'), previous);

      final u2 = DateTime.utc(2026, 10, 2);
      await supply(f, 'run-r2', const [], until: u2);
      final completed = await intake.accept(runId: 'run-r2', candidates: const [], now: now);
      expect(completed.repeated, isFalse);
      expect(completed.outcomes, isEmpty);
      expect(await f.proposals.watermark('acme'), u2);

      final repeated = await intake.accept(
        runId: 'run-r2',
        candidates: [
          candidate(['task-a']),
        ],
        now: now,
      );
      expect(repeated.repeated, isTrue);
      expect(repeated.outcomes, isEmpty);
      expect(await f.proposals.listHeldPatterns('acme'), isEmpty);
      expect((await f.proposals.supplyFor('run-r2'))!.completedAt, now);
    });
  });

  test('an intake failing while it writes its second candidate stores nothing and moves no watermark', () async {
    await withStore((f, intake) async {
      final previous = DateTime.utc(2026, 9, 30);
      await f.completedSupply('run-previous', 'acme', previous);
      final earlier = HeldBackPattern(
        projectId: 'acme',
        pattern: 'earlier pattern',
        target: skillFile,
        problem: 'kept as it was',
        citedRuns: [task('task-z')],
        updatedAt: previous,
      );
      await f.proposals.upsertHeldPattern(earlier);
      await supply(f, 'run-r', [task('task-a'), task('task-b'), task('task-c')]);
      final candidates = [
        candidate(['task-a', 'task-b', 'task-c']),
        candidate(['task-a'], pattern: 'earlier pattern'),
      ];

      Future<void> expectUnchanged() async {
        expect(await f.proposals.listProposals(), isEmpty);
        final held = await f.proposals.listHeldPatterns('acme');
        expect(
          [for (final row in held) (row.pattern, row.problem, ids(row.citedRuns))],
          [('earlier pattern', 'kept as it was', 'task-z')],
        );
        expect(await f.proposals.watermark('acme'), previous);
        expect((await f.proposals.supplyFor('run-r'))!.completedAt, isNull);
      }

      // Executes: the first candidate's insert, then its held-back delete, then the second candidate's upsert.
      final failing = FailingDatabaseBackend(f.backend, failAt: 3);
      await expectLater(
        ImprovementIntake(failing).accept(runId: 'run-r', candidates: candidates, now: now),
        throwsA(isA<StateError>()),
      );
      expect(failing.executeCount, 3);
      await expectUnchanged();

      await f.backend.execute('ALTER TABLE improvement_held_patterns RENAME TO improvement_held_patterns_away');
      try {
        await expectLater(intake.accept(runId: 'run-r', candidates: candidates, now: now), throwsA(anything));
      } finally {
        await f.backend.execute('ALTER TABLE improvement_held_patterns_away RENAME TO improvement_held_patterns');
      }
      await expectUnchanged();

      final report = await intake.accept(runId: 'run-r', candidates: candidates, now: now);
      expect(report.outcomes.map((outcome) => outcome.runtimeType), [ProposalRaised, ProposalHeldBack]);
      expect(await f.proposals.watermark('acme'), u);
    });
  });

  test('a run that read no signals refuses every candidate and writes nothing', () async {
    await withStore((f, intake) async {
      final ImprovementIntakeReport report = await intake.accept(
        runId: 'run-unread',
        candidates: [
          candidate(['task-a', 'task-b', 'task-c']),
          candidate(['task-a'], pattern: 'other'),
        ],
        now: now,
      );

      expect((report.projectId, report.repeated), (null, false));
      expect(
        [for (final outcome in report.outcomes.cast<ProposalRefused>()) (outcome.candidateIndex, outcome.reason)],
        [(0, ProposalRefusal.noSignalsSupplied), (1, ProposalRefusal.noSignalsSupplied)],
      );
      expect(await f.proposals.listProposals(), isEmpty);
      expect(await f.proposals.listHeldPatterns('acme'), isEmpty);
      expect(await f.proposals.supplyFor('run-unread'), isNull);
    });
  });
}
