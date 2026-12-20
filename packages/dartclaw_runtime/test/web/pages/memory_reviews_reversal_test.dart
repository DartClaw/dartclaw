import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_core/src/memory/memory_corpus_service.dart' show MemoryCorpusTransition;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DatabaseBackend;
import 'package:dartclaw_runtime/src/memory/memory_apply_service.dart';
import 'package:dartclaw_runtime/src/templates/loader.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../../../dartclaw_core/test/storage/postgres_live_support.dart';
import '../../integration/memory_review_fixture.dart';
import '../../test_utils.dart';
import 'memory_review_page_support.dart';

void main() {
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(resetTemplates);

  test('reverses both applied entries only on explicit confirmation', _reversesBothEntries);
  test('reverses both applied entries only on explicit confirmation and preserves the connected published fact', () {
    return withPostgresBackend((backend, _) async {
      await PostgresSchemaGate.prepare(backend, databaseIdentity: backend.databaseIdentity);
      await _reversesBothEntries(backend);
    });
  }, tags: 'integration');

  for (final timing in ['before preview', 'after preview']) {
    test('refuses stale and unauthorized reversal routes when the entry changes $timing', () async {
      final fixture = await ReviewFixture.open();
      final review = await fixture.prepare();
      expect((await fixture.decide(review)).json['status'], 'saved');
      final page = await wireReviewMemoryPage(fixture);
      final uri = reversalUri(fixture, review['id'] as String);
      final previous = timing == 'after preview' ? await reversalRequest(page, uri) : null;
      await _competingEdit(fixture);
      final revision = (await fixture.corpus.manifest()).collectionRevision;
      final blocked = await reversalRequest(page, uri, decision: previous?['decision'] as String?);
      expect(blocked['status'], 'blocked');
      expect(blocked, isNot(contains('decision')));
      expect(
        blocked['changes'],
        unorderedEquals([containsPair('current', 'Dependency delayed'), containsPair('current', 'Book the room')]),
      );
      final invalid = await reversalRequest(page, uri, decision: 'guess');
      expect(invalid['status'], 'blocked');
      final current = await page.get('/memory?entry=${(blocked['changes'] as List).first['entry_id']}');
      expect(current, contains('Dependency delayed'));
      expect((await reversalRequest(page, uri))['status'], 'blocked');
      expect(await fixture.values, ['Book the room', 'Dependency delayed']);
      expect((await fixture.corpus.manifest()).collectionRevision, revision);
      expect(fixture.calls, 1);
    });
  }

  test('refuses stale and unauthorized reversal routes after a supported stopped edit', () async {
    final fixture = await ReviewFixture.open();
    final pending = await fixture.prepare();
    expect((await fixture.decide(pending)).json['status'], 'saved');
    final approved = (await fixture.corpus.readCorpus()).topics
        .singleWhere((topic) => topic.topic == 'launch')
        .entries
        .single;
    final workspace = fixture.corpus.workspaceDir;
    await fixture.close();
    for (final locator in ['MEMORY.md', 'memory/topics/launch.md']) {
      final file = File('$workspace/$locator');
      file.writeAsStringSync(file.readAsStringSync().replaceAll('Thursday', 'Launch date suspended'));
    }
    fixture.wire();
    final current = (await fixture.corpus.readCorpus()).topics
        .singleWhere((topic) => topic.topic == 'launch')
        .entries
        .single;
    expect(current.revision, approved.revision);
    expect(current.content, 'Launch date suspended');
    expect((await fixture.corpus.manifest()).collectionRevision, fixture.base + 2);

    final page = await wireReviewMemoryPage(fixture);
    final uri = reversalUri(fixture, pending['id'] as String);
    final blocked = await reversalRequest(page, uri);
    expect(blocked['status'], 'blocked');
    expect(blocked, isNot(contains('decision')));
    expect(
      blocked['changes'],
      unorderedEquals([containsPair('current', 'Launch date suspended'), containsPair('current', 'Book the room')]),
    );
    expect((await reversalRequest(page, uri, decision: 'guess'))['status'], 'blocked');
    expect(await fixture.values, ['Book the room', 'Launch date suspended']);
    expect((await fixture.corpus.manifest()).collectionRevision, fixture.base + 2);
    expect(fixture.calls, 1);
  });

  test('refuses stale and unauthorized reversal routes across corpus selection, access loss and settlement', () async {
    final fixture = await ReviewFixture.open();
    final review = await fixture.prepare();
    expect((await fixture.decide(review)).json['status'], 'saved');
    final reviewId = review['id'] as String;
    final page = await wireReviewMemoryPage(fixture);
    final uri = reversalUri(fixture, reviewId);
    final preview = await reversalRequest(page, uri);
    final decision = preview['decision'] as String;
    final foreign = reversalUri(fixture, reviewId, selector: page.agentSelector);
    final foreignList = await page.get('/memory?view=reviews&corpus=${page.agentSelector}');
    expect(foreignList, isNot(contains(reviewId)));
    final foreignDetail = await page.get(
      '/memory?view=reviews&source=${fixture.sessionId}'
      '&review=$reviewId&corpus=${page.agentSelector}',
    );
    expect(foreignDetail, contains('Review unavailable'));
    expect(foreignDetail, isNot(contains('data-dc-session-summary-review-value')));
    expect(await reversalRequest(page, foreign), {'status': 'unavailable'});
    expect(await reversalRequest(page, foreign, decision: decision), {'status': 'unavailable'});
    for (final method in ['GET', 'POST']) {
      final denied = await page.handler(Request(method, uri));
      expect(denied.statusCode, 401);
      final raw = await denied.readAsString();
      expect(raw, isNot(contains('Thursday')));
    }
    fixture.destinationAvailable = false;
    expect(await reversalRequest(page, uri), {'status': 'unavailable'});
    expect(await reversalRequest(page, uri, decision: decision), {'status': 'unavailable'});
    fixture.destinationAvailable = true;
    fixture.onTransition = (transition) async {
      if (transition == MemoryCorpusTransition.beforeCommitMarker) fixture.destinationAvailable = false;
    };
    expect(await reversalRequest(page, uri, decision: decision), {'status': 'unavailable'});
    expect((await fixture.corpus.manifest()).collectionRevision, fixture.base + 1);
    expect(await fixture.values, ['Book the room', 'Thursday']);
    expect((await page.get('/memory?corpus=${page.agentSelector}')), contains('Agent A baseline'));
    expect(fixture.calls, 1);
  });
}

Future<void> _competingEdit(ReviewFixture fixture) async {
  final corpus = await fixture.corpus.readCorpus();
  final target = corpus.topics.singleWhere((topic) => topic.topic == 'launch').entries.single;
  final result = await MemoryApplyService(corpus: fixture.corpus, reconcileIndex: (_, _, _, _, _) {}).apply(
    {
      'expectedRevision': corpus.index.metadata.revision,
      'operations': [
        {
          'kind': 'revise',
          'correlationId': 'edit',
          'targetId': target.id,
          'expectedEntryRevision': target.revision,
          'topic': target.topic,
          'content': 'Dependency delayed',
          'state': 'active',
        },
      ],
    },
    userId: 'owner',
    provenance: MemorySourceRef(sourceLocator: 'operator edit', caller: 'owner'),
  );
  expect(result['canonicalOutcome'], 'committed');
}

Future<void> _reversesBothEntries([DatabaseBackend? backend]) async {
  final fixture = await ReviewFixture.open();
  final baseline = (await fixture.corpus.readCorpus()).topics.single.entries.single;
  final review = await fixture.prepare();
  expect((await fixture.decide(review)).json['status'], 'saved');
  final approvedRevision = fixture.base + 1;
  final original = (await fixture.messages.getMessages(fixture.sessionId)).map((row) => row.content).toList();
  await fixture.reopen();
  final page = await wireReviewMemoryPage(fixture, preparedBackend: backend);
  final graph = backend == null ? null : page.storage.kg;
  await graph?.addFact(
    entity: 'launch',
    predicate: 'confirmed',
    value: 'Shared Thursday',
    validFrom: '2026-12-01T00:00:00Z',
    source: 'Published independently',
  );
  final published = graph == null ? null : (await graph.query(entity: 'launch')).single;
  final reviewId = review['id'] as String;
  final path = '/memory?view=reviews&source=${fixture.sessionId}&review=$reviewId';
  final list = await page.get('/memory?view=reviews');
  expect(list, allOf(contains('Applied'), contains('review=$reviewId')));
  expect(await page.get(path), contains('data-dc-session-summary-corpus-value="owner"'));
  final uri = reversalUri(fixture, reviewId);
  final first = await reversalRequest(page, uri);
  expect(first, containsPair('status', 'preview'));
  expect(first['audience'], 'owner');
  expect(
    first['changes'],
    unorderedEquals([containsPair('restore', 'Monday'), containsPair('current', 'Book the room')]),
  );
  expect(
    (first['changes'] as List).singleWhere((item) => (item as Map)['current'] == 'Book the room'),
    isNot(containsPair('restore', anything)),
  );
  // Returning to Applied cancels the preview without a decision request.
  expect(await page.get('/memory?view=reviews'), contains('Applied'));
  expect((await fixture.corpus.manifest()).collectionRevision, approvedRevision);
  expect(await fixture.values, ['Book the room', 'Thursday']);
  final reopened = await reversalRequest(page, uri);
  expect(reopened, first);
  final saved = await reversalRequest(page, uri, decision: reopened['decision'] as String);
  expect(saved['status'], 'reversed');
  expect(saved['receipt'], containsPair('effective_changes', 2));
  expect(saved['receipt'], containsPair('committed_revision', approvedRevision + 1));
  expect(await reversalRequest(page, uri), saved);
  final corpus = await fixture.corpus.readCorpus();
  final restored = corpus.topics.single.entries.single;
  expect(restored.id, baseline.id);
  expect(restored.content, baseline.content);
  expect(restored.revision, baseline.revision + 2);
  expect(restored.provenance.sourceLocator, baseline.provenance.sourceLocator);
  expect(restored.created, baseline.created);
  expect(
    corpus.audit?.records.single.entryId,
    (first['changes'] as List).singleWhere((item) => (item as Map)['current'] == 'Book the room')['entry_id'],
  );
  expect((await fixture.messages.getMessages(fixture.sessionId)).map((row) => row.content), original);
  if (graph != null) expect((await graph.query(entity: 'launch')).single.toJson(), published!.toJson());
  expect(fixture.calls, 1);
  expect(await page.get('/memory?view=reviews'), contains('Reversed'));
}
