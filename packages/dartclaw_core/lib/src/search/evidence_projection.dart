import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import '../knowledge/evidence_locator.dart';
import '../knowledge/evidence_record.dart';
import '../memory/memory_file_service.dart';

/// One scoped query over the active evidence corpus.
typedef EvidenceSearch = Future<List<SearchResult>> Function(
  String query, {
  required int limit,
  DomainLabels? anyLabelOf,
  SearchDiagnosticsSink? diagnostics,
});

/// Maps live evidence between authoritative records and the search corpus.
abstract final class EvidenceProjection {
  /// Evidence belongs to one shared corpus.
  static const userId = 'shared';

  /// Binds lexical search to the shared corpus with optional label admission.
  static EvidenceSearch bindLexicalSearch(FullTextIndex index) =>
      (query, {required limit, anyLabelOf, diagnostics}) => anyLabelOf == null
      ? index.search(query, userId: EvidenceProjection.userId, limit: limit)
      : (index as ScopedFullTextIndex).searchScoped(
          query,
          userId: EvidenceProjection.userId,
          limit: limit,
          anyLabelOf: anyLabelOf,
        );

  /// Projects a record using its stable locator and stored attribution.
  static SearchDocument toDocument(EvidenceLocator locator, EvidenceRecordInput record) => SearchDocument(
    id: locator.toString(),
    chunks: chunksFor(text(title: record.title, body: record.body)),
    metadata: {'url': record.url, 'author': record.author},
    timestamp: record.createdAt,
    labels: record.domains,
  );

  /// Returns the record's full text, with its optional title.
  static String text({required String? title, required String body}) => title == null ? body : '$title\n\n$body';

  /// Stored search chunks, including a placeholder for whitespace-only input.
  static List<String> chunksFor(String text) => switch (MemoryFileService.splitParagraphs(text)) {
    [] => [text[0]],
    final chunks => chunks,
  };

  /// Projects an admitted search hit to attributed third-party text.
  static MemorySearchResult toSearchResult(SearchResult result) {
    final locator = EvidenceLocator.tryParse(result.id);
    if (locator == null) throw const FormatException('Invalid evidence search locator');
    return _result(locator, result.chunk, result.score, result.metadata['url']!, result.metadata['author']!);
  }

  /// Projects an admitted locator lookup to its full attributed text.
  static MemorySearchResult toReadResult(EvidenceRecord record) =>
      _result(record.locator, text(title: record.title, body: record.body), 0, record.url, record.author);

  static MemorySearchResult _result(EvidenceLocator locator, String text, double score, String url, String author) =>
      MemorySearchResult(
        text: text,
        source: locator.source,
        score: score,
        role: 'evidence',
        provenance: 'third-party',
        locator: locator.toString(),
        url: url,
        author: author,
      );
}
