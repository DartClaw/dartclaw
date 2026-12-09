@Tags(['integration'])
library;

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show PrCreator, TaskService;
import 'package:dartclaw_runtime/src/improvement/improvement_inbox.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeProjectService, InMemoryTaskRepository;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowService;
import 'package:dartclaw_workflow/testing.dart' show InMemoryWorkflowRunRepository;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../../dartclaw_core/test/storage/postgres_live_support.dart';
import 'improvement_inbox_fixture.dart';

typedef _Inbox = ({ImprovementInbox inbox, ImprovementProposalRepository proposals, List<GitHubCall> calls});

void main() {
  final now = DateTime(2026, 11, 26, 14, 32);

  Future<void> withInbox(
    Future<void> Function(_Inbox f) body, {
    List<ImprovementProposal>? proposals,
    Map<String, (int, String)> answers = const {},
    PrCreator? client,
    FakeProjectService? projects,
    Map<String, Object?>? proposerReport,
    WorkflowRunStatus proposerStatus = WorkflowRunStatus.completed,
  }) => withPostgresBackend((backend, _) async {
    await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
    final repository = ImprovementProposalRepository(backend);
    for (final proposal in proposals ?? InboxFixture.all) {
      await repository.insertProposal(proposal);
    }
    final dir = Directory.systemTemp.createTempSync('improvement_inbox_live_');
    final eventBus = EventBus();
    final taskRepo = InMemoryTaskRepository();
    final runRepo = InMemoryWorkflowRunRepository();
    await InboxFixture.seedRuns(taskRepo, runRepo, proposerReport: proposerReport, proposerStatus: proposerStatus);
    final tasks = TaskService(taskRepo, eventBus: eventBus);
    final kv = KvService(filePath: p.join(dir.path, 'kv.json'));
    final workflows = WorkflowService.lifecycleOnly(
      repository: runRepo,
      taskService: tasks,
      messageService: MessageService(baseDir: p.join(dir.path, 'sessions')),
      eventBus: eventBus,
      kvService: kv,
      dataDir: dir.path,
    );
    final calls = <GitHubCall>[];
    try {
      await body((
        inbox: ImprovementInbox(
          proposals: repository,
          pullRequests:
              client ?? PrCreator(credentials: InboxFixture.credentials, apiRunner: gitHubAnswering(answers, calls)),
          projects: projects ?? FakeProjectService(projects: InboxFixture.projects),
          tasks: tasks,
          workflows: workflows,
        ),
        proposals: repository,
        calls: calls,
      ));
    } finally {
      await workflows.dispose();
      await tasks.dispose();
      await kv.dispose();
      dir.deleteSync(recursive: true);
    }
  });

  List<String> ids(List<ImprovementInboxItem> items) => [for (final item in items) item.proposal.id];

  group('ImprovementInbox.load', () {
    test('S02/S05 orders each tab newest first with project names, the proposer run and the cited runs', () async {
      await withInbox(answers: {'/repos/acme/website/pulls/212': prOpen}, (f) async {
        final snapshot = await f.inbox.load(now: now);

        expect(ids(snapshot.needsReview), ['proposal-a', 'proposal-b', 'proposal-c']);
        expect(ids(snapshot.resolved), ['proposal-g', 'proposal-d', 'proposal-e', 'proposal-f', 'proposal-h']);
        expect([for (final item in snapshot.needsReview) item.projectName], ['Website', 'Cookbook', 'Intranet']);

        final b = snapshot.needsReview[1];
        expect(b.proposerRun, (title: 'improvement-proposals', href: '/workflows/run-proposer'));
        expect(
          [for (final cited in b.citations) (cited.citation.kind, cited.run)],
          [
            (CitedRunKind.workflow, (title: 'implement-story', href: '/workflows/run-1')),
            (CitedRunKind.task, (title: 'Add retry to webhook sender', href: '/tasks/task-1')),
            (CitedRunKind.task, null),
            (CitedRunKind.workflow, (title: 'review', href: '/workflows/run-2')),
          ],
        );
        expect(b.citations[2].citation.id, InboxFixture.deletedTaskId);
        expect(
          [for (final cited in b.citations) cited.citation.signalAt],
          [for (final run in InboxFixture.b.citedRuns) run.signalAt],
        );
      });
    });

    test('S03 reads each open PR once by its URL and records merged, closed, open and not found', () async {
      final open = [
        for (final (id, n) in [('pr-open', 1), ('pr-merged', 2), ('pr-closed', 3), ('pr-missing', 4)])
          InboxFixture.proposal(
            id,
            project: 'website',
            problem: id,
            target: InboxFixture.projectFileA,
            createdAt: DateTime(2026, 11, 26, n),
            kind: ImprovementProposalKind.pullRequest,
            url: 'https://github.com/acme/website/pull/$n',
          ),
      ];
      await withInbox(
        proposals: [...open, ...InboxFixture.all.where((proposal) => proposal.id != 'proposal-a')],
        answers: {
          '/repos/acme/website/pulls/1': prOpen,
          '/repos/acme/website/pulls/2': prMerged,
          '/repos/acme/website/pulls/3': prClosed,
          '/repos/acme/website/pulls/4': prMissing,
        },
        (f) async {
          final snapshot = await f.inbox.load(now: now);

          expect(
            f.calls.map((call) => '${call.method} ${call.uri.path}'),
            unorderedEquals([
              'GET /repos/acme/website/pulls/1',
              'GET /repos/acme/website/pulls/2',
              'GET /repos/acme/website/pulls/3',
              'GET /repos/acme/website/pulls/4',
            ]),
          );
          expect(f.calls.map((call) => call.headers['authorization']).toSet(), {'Bearer ghp_inbox'});

          Future<(ImprovementProposalState, String?, DateTime?, DateTime?)> stored(String id) async {
            final proposal = (await f.proposals.getProposal(id))!;
            return (proposal.state, proposal.remoteStatus, proposal.stateRefreshedAt, proposal.resolvedAt);
          }

          final at = now.toUtc();
          expect(await stored('pr-open'), (ImprovementProposalState.open, 'open', at, null));
          expect(await stored('pr-merged'), (ImprovementProposalState.approved, 'merged', at, at));
          expect(await stored('pr-closed'), (ImprovementProposalState.rejected, 'closed', at, at));
          expect(await stored('pr-missing'), (ImprovementProposalState.open, 'not_found', at, null));
          expect(ids(snapshot.needsReview), ['pr-missing', 'pr-open', 'proposal-b', 'proposal-c']);
          expect(ids(snapshot.resolved).take(2), ['pr-closed', 'pr-merged']);
          expect(snapshot.refreshedAt, now);
          expect(snapshot.staleSince, isNull);
        },
      );
    });

    test('S04 leaves every record unchanged when GitHub cannot be asked, and names the last refresh', () async {
      final unreachable = <String, PrCreator>{
        'refused': PrCreator(
          credentials: InboxFixture.credentials,
          apiRunner: (method, uri, {required headers, body}) async => throw const SocketException('refused'),
        ),
        '502': PrCreator(
          credentials: InboxFixture.credentials,
          apiRunner: gitHubAnswering({'/repos/acme/website/pulls/212': (502, 'Bad Gateway')}, []),
        ),
        '401': PrCreator(
          credentials: InboxFixture.credentials,
          apiRunner: gitHubAnswering({'/repos/acme/website/pulls/212': (401, '{}')}, []),
        ),
        'no token': PrCreator(apiRunner: gitHubAnswering({'/repos/acme/website/pulls/212': prMerged}, [])),
      };
      for (final MapEntry(key: reason, value: client) in unreachable.entries) {
        await withInbox(client: client, (f) async {
          final before = (await f.proposals.getProposal('proposal-a'))!;
          final snapshot = await f.inbox.load(now: now);

          final after = (await f.proposals.getProposal('proposal-a'))!;
          expect(
            (after.state, after.remoteStatus, after.stateRefreshedAt),
            (before.state, before.remoteStatus, before.stateRefreshedAt),
            reason: reason,
          );
          expect(after.stateRefreshedAt!.isAtSameMomentAs(InboxFixture.aRefreshedAt), isTrue, reason: reason);
          expect(snapshot.staleSince!.lastRefreshedAt!.isAtSameMomentAs(InboxFixture.aRefreshedAt), isTrue);
          expect(snapshot.refreshedAt, isNull, reason: reason);
          expect(snapshot.needsReview.first.refreshFailed, isTrue, reason: reason);
          expect(snapshot.needsReview.skip(1).any((item) => item.refreshFailed), isFalse, reason: reason);
        });
      }

      final neverRefreshed = InboxFixture.proposal(
        'pr-new',
        project: 'website',
        problem: 'new',
        target: InboxFixture.projectFileA,
        createdAt: DateTime(2026, 11, 26),
        kind: ImprovementProposalKind.pullRequest,
        url: 'https://github.com/acme/website/pull/300',
      );
      await withInbox(proposals: [neverRefreshed, ...InboxFixture.all], client: unreachable['502'], (f) async {
        final snapshot = await f.inbox.load(now: now);
        expect(snapshot.staleSince, isNotNull);
        expect(snapshot.staleSince!.lastRefreshedAt, isNull);
      });
    });

    test('an unpublished proposal carries the publish error its proposer run reported for it', () async {
      final report = {
        'repeated': false,
        'raised': [
          {'proposal_id': 'proposal-a', 'published': 'pull_request', 'url': InboxFixture.prA},
          {'proposal_id': 'proposal-u', 'published': null, 'detail': InboxFixture.unpublishedDetail},
          {'proposal_id': 'proposal-b', 'published': null, 'detail': 'Not published: an earlier failure'},
        ],
        'held_back': const <Object?>[],
        'duplicates': const <Object?>[],
        'refused': const <Object?>[],
      };
      await withInbox(
        proposals: [InboxFixture.unpublished, ...InboxFixture.all],
        answers: {'/repos/acme/website/pulls/212': prOpen},
        proposerReport: report,
        (f) async {
          final snapshot = await f.inbox.load(now: now);
          final errors = {for (final item in snapshot.needsReview) item.proposal.id: item.publishError};
          expect(errors, {
            'proposal-u': InboxFixture.unpublishedDetail,
            'proposal-a': null,
            'proposal-b': null,
            'proposal-c': null,
          });
          expect((await f.inbox.item('proposal-u'))!.publishError, InboxFixture.unpublishedDetail);
        },
      );

      await withInbox(proposals: [InboxFixture.unpublished], (f) async {
        expect((await f.inbox.item('proposal-u'))!.publishError, isNull, reason: 'the run stored no report');
      });
    });

    test('S06 counts approved and rejected proposals, never open ones', () async {
      await withInbox(answers: {'/repos/acme/website/pulls/212': prOpen}, (f) async {
        final snapshot = await f.inbox.load(now: now);
        expect((snapshot.approvedCount, snapshot.rejectedCount, snapshot.needsReview.length), (3, 2, 3));
      });
    });

    test('with no open PR proposal, a load asks GitHub nothing and records no refresh', () async {
      await withInbox(proposals: InboxFixture.all.where((proposal) => proposal.id != 'proposal-a').toList(), (f) async {
        final snapshot = await f.inbox.load(now: now);
        expect(f.calls, isEmpty);
        expect(snapshot.refreshedAt, isNull);
        expect(snapshot.staleSince, isNull);
      });
    });

    test('a load without refresh asks GitHub nothing and names the last recorded refresh', () async {
      await withInbox(answers: {'/repos/acme/website/pulls/212': prMerged}, (f) async {
        final snapshot = await f.inbox.load(now: now, refresh: false);
        expect(f.calls, isEmpty);
        expect(snapshot.refreshedAt!.isAtSameMomentAs(InboxFixture.aRefreshedAt), isTrue);
        expect(snapshot.staleSince, isNull);
        expect(ids(snapshot.needsReview).first, 'proposal-a');
      });
    });

    test('a load without refresh keeps the last refresh failure, so an action does not hide a stale PR', () async {
      final unreachable = PrCreator(
        credentials: InboxFixture.credentials,
        apiRunner: gitHubAnswering({'/repos/acme/website/pulls/212': (502, 'Bad Gateway')}, []),
      );
      await withInbox(client: unreachable, (f) async {
        await f.inbox.load(now: now);
        final snapshot = await f.inbox.load(now: now, refresh: false);
        expect(snapshot.staleSince!.lastRefreshedAt!.isAtSameMomentAs(InboxFixture.aRefreshedAt), isTrue);
        expect([for (final item in snapshot.needsReview) item.refreshFailed], [true, false, false]);
      });
      await withInbox(answers: {'/repos/acme/website/pulls/212': prOpen}, (f) async {
        await f.inbox.load(now: now);
        final snapshot = await f.inbox.load(now: now, refresh: false);
        expect(snapshot.staleSince, isNull);
        expect(snapshot.needsReview.any((item) => item.refreshFailed), isFalse);
      });
    });

    test('a silent GitHub costs one read timeout per load, because the reads run concurrently', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((_) {});
      // Six reads at 200 ms each take 1.2 s run one after another, so the 1 s bound fails unless they overlap.
      final more = [
        for (var n = 1; n <= 5; n++)
          InboxFixture.proposal(
            'proposal-a$n',
            project: 'website',
            problem: 'more $n',
            target: InboxFixture.projectFileA,
            createdAt: DateTime(2026, 11, 26, n),
            kind: ImprovementProposalKind.pullRequest,
            url: 'https://github.com/acme/website/pull/${212 + n}',
          ),
      ];
      await withInbox(
        proposals: [...more, InboxFixture.a],
        client: PrCreator(
          credentials: InboxFixture.credentials,
          apiBaseUri: Uri.parse('http://127.0.0.1:${server.port}'),
          readTimeout: const Duration(milliseconds: 200),
        ),
        (f) async {
          final stopwatch = Stopwatch()..start();
          final snapshot = await f.inbox.load(now: now);
          stopwatch.stop();

          expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
          expect([for (final item in snapshot.needsReview) item.refreshFailed], List.filled(6, true));
        },
      );
    });
  });

  group('ImprovementInbox actions', () {
    Future<(ImprovementProposalState, String?, DateTime?)> stored(_Inbox f, String id) async {
      final proposal = (await f.proposals.getProposal(id))!;
      return (proposal.state, proposal.url, proposal.resolvedAt);
    }

    test('S07 marks an issue draft filed with or without its URL, and refuses an invalid URL', () async {
      await withInbox((f) async {
        for (final invalid in ['javascript:alert(1)', 'ftp://example.com/x', 'not a url', 'https://']) {
          expect(await f.inbox.markFiled('proposal-b', issueUrl: invalid, now: now), ImprovementAction.invalidIssueUrl);
          expect(await stored(f, 'proposal-b'), (ImprovementProposalState.open, null, null), reason: invalid);
        }
        expect(
          await f.inbox.markFiled('proposal-b', issueUrl: ' ${InboxFixture.issueG} ', now: now),
          ImprovementAction.done,
        );
        expect(await stored(f, 'proposal-b'), (ImprovementProposalState.approved, InboxFixture.issueG, now.toUtc()));
      });

      await withInbox((f) async {
        expect(await f.inbox.markFiled('proposal-b', issueUrl: '', now: now), ImprovementAction.done);
        expect(await stored(f, 'proposal-b'), (ImprovementProposalState.approved, null, now.toUtc()));
      });
    });

    test('S08 marks a patch draft applied, and dismisses drafts, a not-found PR and an unpublished proposal', () async {
      final missing = InboxFixture.proposal(
        'pr-missing',
        project: 'website',
        problem: 'missing',
        target: InboxFixture.projectFileA,
        createdAt: DateTime(2026, 11, 26),
        kind: ImprovementProposalKind.pullRequest,
        url: 'https://github.com/acme/website/pull/404',
        remoteStatus: 'not_found',
        stateRefreshedAt: DateTime(2026, 11, 25),
      );
      await withInbox(proposals: [missing, InboxFixture.unpublished, ...InboxFixture.all], (f) async {
        expect(await f.inbox.markApplied('proposal-c', now: now), ImprovementAction.done);
        expect(await stored(f, 'proposal-c'), (ImprovementProposalState.approved, null, now.toUtc()));

        expect(await f.inbox.dismiss('proposal-b', now: now), ImprovementAction.done);
        expect(await stored(f, 'proposal-b'), (ImprovementProposalState.rejected, null, now.toUtc()));

        expect(await f.inbox.dismiss('pr-missing', now: now), ImprovementAction.done);
        final pr = (await f.proposals.getProposal('pr-missing'))!;
        expect(
          (pr.state, pr.remoteStatus, pr.resolvedAt),
          (ImprovementProposalState.rejected, 'not_found', now.toUtc()),
        );

        expect(await f.inbox.dismiss('proposal-u', now: now), ImprovementAction.done);
        expect(await stored(f, 'proposal-u'), (ImprovementProposalState.rejected, null, now.toUtc()));
        final held = await f.proposals.heldPattern(
          projectId: 'website',
          pattern: InboxFixture.unpublished.pattern,
          target: InboxFixture.unpublished.target,
        );
        expect(held?.lastRejectedAt, now.toUtc(), reason: 'a dismissal is a rejection of the pattern');
      });

      await withInbox((f) async {
        expect(await f.inbox.dismiss('proposal-c', now: now), ImprovementAction.done);
        expect(await stored(f, 'proposal-c'), (ImprovementProposalState.rejected, null, now.toUtc()));
      });
    });

    test('an unpublished proposal whose proposer run is still running is publishing and cannot be dismissed', () async {
      for (final status in [WorkflowRunStatus.running, WorkflowRunStatus.paused]) {
        await withInbox(proposals: [InboxFixture.unpublished], proposerStatus: status, (f) async {
          final snapshot = await f.inbox.load(now: now);
          expect(snapshot.needsReview.single.publishing, isTrue, reason: status.name);
          expect((await f.inbox.item('proposal-u'))!.publishing, isTrue, reason: status.name);

          expect(await f.inbox.dismiss('proposal-u', now: now), ImprovementAction.notApplicable, reason: status.name);
          expect(await stored(f, 'proposal-u'), (ImprovementProposalState.open, null, null), reason: status.name);
        });
      }

      for (final status in [WorkflowRunStatus.completed, WorkflowRunStatus.failed, WorkflowRunStatus.cancelled]) {
        await withInbox(proposals: [InboxFixture.unpublished], proposerStatus: status, (f) async {
          expect((await f.inbox.item('proposal-u'))!.publishing, isFalse, reason: status.name);
          expect(await f.inbox.dismiss('proposal-u', now: now), ImprovementAction.done, reason: status.name);
        });
      }
    });

    test('S09 an action that does not apply changes nothing and says why', () async {
      await withInbox(proposals: [InboxFixture.unpublished, ...InboxFixture.all], (f) async {
        final before = {
          for (final proposal in await f.proposals.listProposals()) proposal.id: await stored(f, proposal.id),
        };

        expect(await f.inbox.markApplied('proposal-b', now: now), ImprovementAction.notApplicable);
        expect(await f.inbox.markFiled('proposal-c', now: now), ImprovementAction.notApplicable);
        expect(await f.inbox.dismiss('proposal-a', now: now), ImprovementAction.notApplicable);
        expect(await f.inbox.markApplied('proposal-u', now: now), ImprovementAction.notApplicable);
        expect(await f.inbox.markFiled('proposal-u', now: now), ImprovementAction.notApplicable);
        expect(await f.inbox.dismiss('proposal-g', now: now), ImprovementAction.alreadyResolved);
        expect(await f.inbox.markFiled('proposal-f', now: now), ImprovementAction.alreadyResolved);
        expect(await f.inbox.markApplied('no-such-id', now: now), ImprovementAction.notFound);
        expect(await f.inbox.dismiss('no-such-id', now: now), ImprovementAction.notFound);

        final after = {
          for (final proposal in await f.proposals.listProposals()) proposal.id: await stored(f, proposal.id),
        };
        expect(after, before);
      });
    });

    test('item reads one proposal without a refresh, and null for an unknown id', () async {
      await withInbox(answers: {'/repos/acme/website/pulls/212': prMerged}, (f) async {
        final item = await f.inbox.item('proposal-a');
        expect(item!.proposal.state, ImprovementProposalState.open);
        expect(item.projectName, 'Website');
        expect(f.calls, isEmpty);
        expect(await f.inbox.item('no-such-id'), isNull);
      });
    });
  });
}
