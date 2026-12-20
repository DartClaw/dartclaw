import 'package:dartclaw_runtime/src/templates/loader.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../integration/memory_review_fixture.dart';
import '../../test_utils.dart';
import 'memory_review_page_support.dart';

void main() {
  setUpAll(() async => initTemplates(await resolveTemplatesDir()));
  tearDownAll(resetTemplates);

  test('Memory Reviews and Session summary reach one decision and preserve corpus selection', () async {
    final fixture = await ReviewFixture.open();
    final pending = await fixture.prepare();
    final scheduled = await fixture.service.prepare(fixture.sessionId, scheduled: true);
    expect(scheduled.summary?.reviewId, pending['id']);
    final reviewId = pending['id'] as String;
    final page = await wireReviewMemoryPage(fixture);
    final list = await page.get('/memory?view=reviews');
    expect(list, contains('Launch planning'));
    expect(list, contains('Review queue'));
    expect(list, contains('review=$reviewId'));
    expect(list, isNot(contains('id="memory-files-card"')));
    final originalLinks = pending['changes'] as List;
    expect(originalLinks, hasLength(2));
    expect((originalLinks.first as Map)['before'], 'Monday');
    expect((originalLinks.first as Map)['after'], 'Thursday');
    final summary = pending['summary'] as Map;
    expect(summary['first'], 1);
    expect(summary['last'], 1);
    expect((summary['findings'] as List).single, containsPair('text', 'Which venue?'));

    final path = '/memory?view=reviews&source=${fixture.sessionId}&review=$reviewId';
    final html = await page.get(path);
    expect(html, contains('data-dc-session-summary-review-value="$reviewId"'));
    final overview = await page.get('/memory?corpus=${page.agentSelector}');
    expect(overview, contains('Personal memory administration'));
    expect(overview, contains('Agent A baseline'));
    expect(overview, isNot(contains(reviewId)));
    final changedCorpus = await page.get('$path&corpus=${page.agentSelector}');
    expect(changedCorpus, contains('Review unavailable'));
    expect(changedCorpus, isNot(contains('review=$reviewId')));
    expect(changedCorpus, isNot(contains('data-dc-session-summary-review-value')));
    final forgedCorpus = await page.get('$path&corpus=unknown');
    expect(forgedCorpus, contains('Review unavailable'));
    expect(forgedCorpus, isNot(contains('data-dc-session-summary-review-value')));
    final rejected = await page.decide(
      fixture.sessionId,
      reviewId,
      pending['decision'] as String,
      selector: page.agentSelector,
    );
    expect(rejected.statusCode, 404);
    expect(await fixture.values, ['Monday']);

    final saved = await Future.wait([
      page.decide(fixture.sessionId, reviewId, pending['decision'] as String),
      fixture.decide(pending),
    ]);
    final response = saved.first as Response;
    expect(response.statusCode, 200);
    final memoryBody = await response.readAsString();
    expect(memoryBody, contains('"effective_changes":2'));
    expect((saved.last as ({int status, Map<String, dynamic> json})).json['status'], 'saved');
    final applied = await page.get('/memory?view=reviews');
    expect(applied, contains('Applied'));
    expect(applied, isNot(contains('>Pending<')));
    expect(await fixture.values, ['Book the room', 'Thursday']);
    expect((await fixture.corpus.manifest()).collectionRevision, fixture.base + 1);
  });
}
