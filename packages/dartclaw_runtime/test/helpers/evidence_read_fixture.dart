import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

const evidenceFixtureSource = 'git:dartclaw';
String evidenceFixtureLocator(String id) => EvidenceLocator(evidenceFixtureSource, id).toString();
String evidenceFixtureUrl(String id) => 'https://example.test/dartclaw/commit/$id';

/// Insertion order is the ranked order for the unit search fixture.
final class EvidenceReadFixture implements DatabaseBackend {
  final records = <String, ({String body, List<String> domains, String author, String? title, String url})>{};
  final reopened = <String>[];

  void add(String id, String body, List<String> domains, {String author = 'kim', String? title, String? url}) {
    records[id] = (body: body, domains: domains, author: author, title: title, url: url ?? evidenceFixtureUrl(id));
  }

  Future<List<SearchResult>> search(
    String query, {
    required int limit,
    DomainLabels? anyLabelOf,
    SearchDiagnosticsSink? diagnostics,
  }) async => [
    for (final entry
        in records.entries
            .where(
              (entry) =>
                  entry.value.body.contains(query) &&
                  (anyLabelOf == null || entry.value.domains.any(anyLabelOf.values.contains)),
            )
            .take(limit))
      SearchResult(
        id: evidenceFixtureLocator(entry.key),
        chunk: entry.value.body,
        score: 1,
        chunkIndex: 0,
        timestamp: DateTime.utc(2026, 11, 1),
        metadata: {'url': entry.value.url, 'author': entry.value.author},
      ),
  ];

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> parameters = const []]) async {
    if (parameters[0] != evidenceFixtureSource) return [];
    final id = parameters[1] as String;
    reopened.add(evidenceFixtureLocator(id));
    final record = records[id];
    if (record == null ||
        (parameters.length == 3 && !record.domains.any((label) => (parameters[2] as String).contains('"$label"')))) {
      return [];
    }
    return [
      {
        'title': record.title,
        'body': record.body,
        'url': record.url,
        'author': record.author,
        'created_at': '2026-11-01T00:00:00Z',
        'domains': record.domains.join(','),
      },
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
