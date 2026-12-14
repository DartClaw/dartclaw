import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:test/test.dart';

void main() {
  test('nonempty whitespace-only evidence still has a chunk', () {
    final body = ' ' * 501;
    final document = EvidenceProjection.toDocument(
      const EvidenceLocator('git:dartclaw', 'blank'),
      EvidenceRecordInput(
        externalId: 'blank',
        body: body,
        author: 'Kim',
        url: 'https://example.test/blank',
        createdAt: DateTime.utc(2026, 11, 1),
      ),
    );

    expect(document.chunks, [body[0]]);
  });

  test('a titled evidence record projects paragraphs, labels, provenance and attribution', () {
    final paragraph = 'release ' * 62 + 'end';
    final domains = DomainLabels.parse(['eng', 'public'], field: 'domains');
    final createdAt = DateTime.utc(2026, 11, 1);
    const id = EvidenceLocator('git:dartclaw', 'a');
    final document = EvidenceProjection.toDocument(
      id,
      EvidenceRecordInput(
        externalId: 'a',
        title: 'Release notes',
        body: '$paragraph\n\nSecond paragraph',
        author: 'Kim',
        url: 'https://example.test/a',
        createdAt: createdAt,
        domains: domains,
      ),
    );
    expect(document.id, 'evidence:git%3Adartclaw:a');
    expect(document.chunks, ['Release notes', paragraph, 'Second paragraph']);
    expect(document.metadata, {'author': 'Kim', 'url': 'https://example.test/a'});
    expect(document.timestamp, createdAt);
    expect(document.labels, domains);
    final result = EvidenceProjection.toSearchResult(
      SearchResult(
        id: document.id,
        chunk: document.chunks.last,
        chunkIndex: 2,
        metadata: document.metadata,
        timestamp: document.timestamp,
        score: 0.75,
      ),
    );
    expect(result.source, 'git:dartclaw');
    expect(result.toRetrievalJson(), {
      'role': 'evidence',
      'snippet': 'Second paragraph',
      'provenance': 'third-party',
      'locator': 'evidence:git%3Adartclaw:a',
      'score': 0.75,
      'url': 'https://example.test/a',
      'author': 'Kim',
    });
  });
}
