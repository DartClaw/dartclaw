import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_search/dartclaw_search.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DomainLabels, FullTextSearchScope, ScopedFullTextIndex;

final class FakeFullTextIndex implements ScopedFullTextIndex {
  new({Iterable<SearchDocument> documents = const [], Iterable<SearchResult> searchResults = const []})
    : documents = {for (final document in documents) document.id: document},
      searchResults = List.of(searchResults);

  Map<String, SearchDocument> documents;
  List<SearchResult> searchResults;
  int searchCalls = 0;
  int fetchCalls = 0;
  int listCalls = 0;
  int countCalls = 0;
  int? lastSearchLimit;
  FullTextSearchScope? lastSearchScope;
  DomainLabels? lastSearchLabels;
  DomainLabels? lastFetchLabels;
  final owners = <String, List<String>>{};
  bool failSearch = false;
  bool failFetch = false;
  bool failCount = false;

  @override
  Future<List<SearchResult>> search(String naturalLanguageQuery, {required String userId, int limit = 20}) async {
    (owners['search'] ??= []).add(userId);
    searchCalls++;
    lastSearchLimit = limit;
    if (failSearch) throw StateError('lexical failed');
    return searchResults.take(limit).toList(growable: false);
  }

  @override
  Future<List<SearchResult>> searchScoped(
    String naturalLanguageQuery, {
    required String userId,
    FullTextSearchScope? scope,
    DomainLabels? anyLabelOf,
    int limit = 20,
  }) async {
    (owners['search'] ??= []).add(userId);
    searchCalls++;
    lastSearchLimit = limit;
    lastSearchScope = scope;
    lastSearchLabels = anyLabelOf;
    if (failSearch) throw StateError('lexical failed');
    return searchResults
        .where(
          (result) => (scope == null || scope.matches(result.id, result.metadata)) && _hasLabel(result.id, anyLabelOf),
        )
        .take(limit)
        .toList(growable: false);
  }

  @override
  Future<List<SearchResult>> listRecent({required String userId, int limit = 20}) async {
    (owners['list'] ??= []).add(userId);
    listCalls++;
    return [
      for (final document in documents.values)
        for (var index = 0; index < document.chunks.length; index++)
          SearchResult(
            id: document.id,
            chunk: document.chunks[index],
            chunkIndex: index,
            metadata: document.metadata,
            timestamp: document.timestamp,
            score: 0,
          ),
    ].take(limit).toList(growable: false);
  }

  @override
  Future<List<SearchDocument>> fetch(Iterable<String> ids, {required String userId}) async {
    (owners['fetch'] ??= []).add(userId);
    fetchCalls++;
    if (failFetch) throw StateError('fetch failed');
    return [for (final id in ids) ?documents[id]];
  }

  @override
  Future<List<SearchDocument>> fetchScoped(
    Iterable<String> ids, {
    required String userId,
    FullTextSearchScope? scope,
    DomainLabels? anyLabelOf,
  }) async {
    lastFetchLabels = anyLabelOf;
    (owners['fetch'] ??= []).add(userId);
    fetchCalls++;
    if (failFetch) throw StateError('fetch failed');
    return [
      for (final id in ids)
        if (documents[id] case final document?
            when (scope == null || scope.matches(document.id, document.metadata)) && _hasLabel(id, anyLabelOf))
          document,
    ];
  }

  @override
  Future<int> count({required String userId, Map<String, String> metadata = const {}}) async {
    (owners['count'] ??= []).add(userId);
    countCalls++;
    if (failCount) throw StateError('count failed');
    return documents.values.fold<int>(0, (total, document) => total + document.chunks.length);
  }

  @override
  Future<int> countMatches(
    String naturalLanguageQuery, {
    required String userId,
    FullTextSearchScope? scope,
    DomainLabels? anyLabelOf,
  }) async {
    (owners['count'] ??= []).add(userId);
    countCalls++;
    if (failCount) throw StateError('count failed');
    return searchResults
        .where(
          (result) => (scope == null || scope.matches(result.id, result.metadata)) && _hasLabel(result.id, anyLabelOf),
        )
        .length;
  }

  bool _hasLabel(String id, DomainLabels? anyLabelOf) =>
      anyLabelOf == null || (documents[id]?.labels.values.any(anyLabelOf.values.contains) ?? false);

  @override
  Future<void> upsert(Iterable<SearchDocument> next, {required String userId, Set<String> retire = const {}}) async {
    for (final id in retire) {
      documents.remove(id);
    }
    for (final document in next) {
      documents[document.id] = document;
    }
  }

  @override
  Future<void> delete(Iterable<String> ids, {required String userId}) async {
    for (final id in ids) {
      documents.remove(id);
    }
  }

  @override
  Future<void> replaceAll(Iterable<SearchDocument> next, {required String userId}) async {
    documents = {for (final document in next) document.id: document};
  }

  @override
  Future<void> verifyIntegrity() async {}
}

final class VectorMutation {
  new({required Iterable<VectorRecord> records, required Set<VectorIdentity> retire})
    : records = List.unmodifiable(records),
      retire = Set.unmodifiable(retire);

  final List<VectorRecord> records;
  final Set<VectorIdentity> retire;
}

final class FakeVectorIndex implements VectorIndex {
  new({Iterable<VectorRecord> records = const [], Iterable<VectorMatch> matches = const [], this.corpus})
    : records = List.of(records),
      matches = List.of(matches);

  /// The lexical corpus these records project, needed only to count missing vectors.
  final FakeFullTextIndex? corpus;
  List<VectorRecord> records;
  List<VectorMatch> matches;
  final searchFingerprints = <String>[];
  final List<VectorMutation> upserts = [];
  final List<List<VectorRecord>> replacements = [];
  int searchCalls = 0;
  int listCalls = 0;
  int? lastSearchLimit;
  final owners = <String, List<String>>{};
  bool failSearch = false;
  bool failCount = false;
  final listedDocuments = <Set<String>?>[];

  final labelsByDocument = <String, DomainLabels>{};
  final metadataByDocument = <String, Map<String, String>>{};
  DomainLabels? lastSearchLabels;

  @override
  Future<List<VectorMatch>> search(
    List<double> queryVector, {
    required String userId,
    required String modelFingerprint,
    int limit = 20,
    DomainLabels? anyLabelOf,
    FullTextSearchScope? scope,
  }) async {
    (owners['search'] ??= []).add(userId);
    searchCalls++;
    lastSearchLimit = limit;
    searchFingerprints.add(modelFingerprint);
    lastSearchLabels = anyLabelOf;
    if (failSearch) throw StateError('vector search failed');
    return matches
        .where(
          (match) =>
              (anyLabelOf == null ||
                  (labelsByDocument[match.documentId]?.values.any(anyLabelOf.values.contains) ?? false)) &&
              (scope == null || scope.matches(match.documentId, metadataByDocument[match.documentId] ?? const {})),
        )
        .take(limit)
        .toList(growable: false);
  }

  @override
  Future<List<VectorRecord>> list({required String userId, Set<String>? documentIds}) async {
    listedDocuments.add(documentIds);
    (owners['list'] ??= []).add(userId);
    listCalls++;
    return [
      for (final record in records)
        if (documentIds == null || documentIds.contains(record.documentId)) record,
    ];
  }

  @override
  Future<int> missingCount({
    required String userId,
    required String modelFingerprint,
    FullTextSearchScope? scope,
  }) async {
    (owners['missingCount'] ??= []).add(userId);
    if (failCount) throw StateError('vector count failed');
    final current = {
      for (final record in records)
        if (record.modelFingerprint == modelFingerprint) (record.documentId, record.chunkIndex, record.contentHash),
    };
    return [
      for (final document in corpus!.documents.values)
        if (scope == null || scope.matches(document.id, document.metadata))
          for (final (index, chunk) in document.chunks.indexed)
            if (!current.contains((document.id, index, sha256.convert(utf8.encode(chunk)).toString()))) index,
    ].length;
  }

  @override
  Future<void> upsert(
    Iterable<VectorRecord> next, {
    required String userId,
    Set<VectorIdentity> retire = const {},
  }) async {
    (owners['upsert'] ??= []).add(userId);
    final mutation = VectorMutation(records: next, retire: retire);
    upserts.add(mutation);
    final retired = mutation.retire;
    records.removeWhere((record) => retired.contains(_identity(record)));
    for (final record in mutation.records) {
      records.removeWhere((existing) => _identity(existing) == _identity(record));
      records.add(record);
    }
  }

  @override
  Future<void> delete(Iterable<VectorIdentity> identities, {required String userId}) async {
    final removed = identities.toSet();
    records.removeWhere((record) => removed.contains(_identity(record)));
  }

  @override
  Future<void> replaceAll(Iterable<VectorRecord> next, {required String userId}) async {
    (owners['replaceAll'] ??= []).add(userId);
    records = List.of(next);
    replacements.add(List.unmodifiable(records));
  }

  static VectorIdentity _identity(VectorRecord record) =>
      VectorIdentity(documentId: record.documentId, chunkIndex: record.chunkIndex);
}

final class FakeEmbeddingProvider implements EmbeddingProvider {
  new({this.modelFingerprint = 'model-v1', this.queryVector = const [1], this.documentVectors, this.beforeQueryResult});

  @override
  final String modelFingerprint;

  List<double> queryVector;
  List<List<double>>? documentVectors;
  final List<String> embeddedDocuments = [];
  int queryCalls = 0;
  int documentCalls = 0;
  bool failQuery = false;
  bool failDocuments = false;
  Future<void> Function()? beforeQueryResult;
  void Function()? afterDocumentEmbedding;

  @override
  Future<List<double>> embedQuery(String query) async {
    queryCalls++;
    await beforeQueryResult?.call();
    if (failQuery) throw StateError('query embedding failed');
    return queryVector;
  }

  @override
  Future<List<List<double>>> embedDocuments(List<String> documents) async {
    documentCalls++;
    embeddedDocuments.addAll(documents);
    if (failDocuments) throw StateError('document embedding failed');
    final output =
        documentVectors ??
        [
          for (var index = 0; index < documents.length; index++) [index + 1.0],
        ];
    afterDocumentEmbedding?.call();
    return output;
  }

  @override
  Future<void> dispose() async {}
}

SearchDocument document(String id, List<String> chunks, {Map<String, String> metadata = const {}}) =>
    SearchDocument(id: id, chunks: chunks, metadata: metadata, timestamp: DateTime.utc(2026, 1, 2));

SearchResult lexicalResult(
  String id,
  String chunk,
  int chunkIndex,
  double score, {
  Map<String, String> metadata = const {},
}) => SearchResult(
  id: id,
  chunk: chunk,
  chunkIndex: chunkIndex,
  metadata: metadata,
  timestamp: DateTime.utc(2026, 1, 2),
  score: score,
);

VectorRecord record(String id, int chunkIndex, String hash, {String fingerprint = 'model-v1', double value = 1}) =>
    VectorRecord(
      documentId: id,
      chunkIndex: chunkIndex,
      contentHash: hash,
      modelFingerprint: fingerprint,
      vector: [value],
    );
