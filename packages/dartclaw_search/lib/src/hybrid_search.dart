import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

part 'current_corpus_inventory.dart';
part 'vector_synchronizer.dart';

const _rrfK = 60;
const _keywordWeight = 0.25;
const _vectorWeight = 0.75;
const _vectorCutoff = 0.20;
const _candidateLimit = 20;

/// Combines owner-scoped lexical and authenticated semantic candidates.
final class HybridSearch {
  /// Creates a search instance for one memory, conversation or evidence corpus.
  new({
    required FullTextIndex lexicalIndex,
    required VectorIndex vectorIndex,
    required EmbeddingProvider embeddingProvider,
    required String sourceLayer,
  }) : _lexicalIndex = lexicalIndex,
       _vectorIndex = vectorIndex,
       _embeddingProvider = embeddingProvider,
       _sourceLayer = _validateSourceLayer(sourceLayer),
       _inventory = _CurrentCorpusInventory(lexicalIndex: lexicalIndex, vectorIndex: vectorIndex);

  final FullTextIndex _lexicalIndex;
  final VectorIndex _vectorIndex;
  final EmbeddingProvider _embeddingProvider;
  final String _sourceLayer;
  final _CurrentCorpusInventory _inventory;

  /// Searches one owner while retaining lexical results when semantic retrieval is unavailable.
  Future<List<SearchResult>> search(
    String query, {
    required String userId,
    int limit = 20,
    FullTextSearchScope? scope,
    DomainLabels? anyLabelOf,
    SearchDiagnosticsSink? diagnostics,
  }) async {
    _validateUserId(userId);
    if (limit <= 0) throw ArgumentError.value(limit, 'limit', 'must be positive');
    if (query.trim().isEmpty) {
      diagnostics?.call(SearchDiagnostics(candidates: const []));
      return const [];
    }
    final candidateLimit = max(_candidateLimit, limit);

    final lexical = _deduplicate(
      await (scope == null && anyLabelOf == null
          ? _lexicalIndex.search(query, userId: userId, limit: candidateLimit)
          : (_lexicalIndex as ScopedFullTextIndex).searchScoped(
              query,
              userId: userId,
              scope: scope,
              anyLabelOf: anyLabelOf,
              limit: candidateLimit,
            )),
      candidateLimit,
    );
    final lexicalIdentities = {
      for (final result in lexical) VectorIdentity(documentId: result.id, chunkIndex: result.chunkIndex),
    };
    List<double> queryVector;
    try {
      queryVector = await _embeddingProvider.embedQuery(query);
      if (!_validVector(queryVector)) throw const FormatException('invalid query vector');
    } on Object {
      return _fallback(lexical, userId, limit, scope, anyLabelOf, diagnostics, reason: 'embeddingFailure');
    }

    List<VectorMatch> matches;
    try {
      matches = await _vectorIndex.search(
        queryVector,
        userId: userId,
        modelFingerprint: _embeddingProvider.modelFingerprint,
        limit: candidateLimit,
        anyLabelOf: anyLabelOf,
      );
    } on Object {
      return _fallback(lexical, userId, limit, scope, anyLabelOf, diagnostics, reason: 'vectorSearchFailure');
    }

    final eligibleMatches = <VectorMatch>[];
    final seenMatches = <VectorIdentity>{};
    for (final match in matches.take(candidateLimit)) {
      final identity = VectorIdentity(documentId: match.documentId, chunkIndex: match.chunkIndex);
      if (scope != null && !lexicalIdentities.contains(identity)) continue;
      if (match.score >= _vectorCutoff && seenMatches.add(identity)) eligibleMatches.add(match);
    }

    List<_CorpusChunk> authenticated;
    try {
      authenticated = await _selectedChunks(
        eligibleMatches.map((match) => match.documentId),
        userId: userId,
        scope: scope,
        anyLabelOf: anyLabelOf,
      );
    } on Object {
      return _fallback(lexical, userId, limit, scope, anyLabelOf, diagnostics, reason: 'vectorAuthenticationFailure');
    }

    final currentByIdentity = {for (final chunk in authenticated) chunk.identity: chunk};
    final vectors = <({_CorpusChunk chunk, int rank})>[];
    var staleCount = 0;
    for (final match in eligibleMatches) {
      final identity = VectorIdentity(documentId: match.documentId, chunkIndex: match.chunkIndex);
      final chunk = currentByIdentity[identity];
      if (chunk == null || chunk.contentHash != match.contentHash) {
        staleCount++;
      } else {
        vectors.add((chunk: chunk, rank: vectors.length + 1));
      }
    }

    final candidates = <VectorIdentity, _FusedCandidate>{};
    for (var index = 0; index < lexical.length; index++) {
      final result = lexical[index];
      final identity = VectorIdentity(documentId: result.id, chunkIndex: result.chunkIndex);
      candidates[identity] = _FusedCandidate(result: result, keywordRank: index + 1);
    }
    for (final vector in vectors) {
      final existing = candidates[vector.chunk.identity];
      if (existing == null) {
        candidates[vector.chunk.identity] = _FusedCandidate(result: vector.chunk.result(0), vectorRank: vector.rank);
      } else {
        existing.vectorRank = vector.rank;
      }
    }

    final ranked = candidates.values.toList(growable: false)..sort(_compareCandidates);
    List<_FusedCandidate> authenticatedRanked;
    try {
      authenticatedRanked = await _authenticateCandidates(ranked, userId, scope, anyLabelOf);
    } on Object {
      return _fallback(
        lexical,
        userId,
        limit,
        scope,
        anyLabelOf,
        diagnostics,
        reason: 'vectorAuthenticationFailure',
        degradations: _staleDegradations(staleCount),
      );
    }

    final selected = authenticatedRanked.take(limit).toList(growable: false);
    if (diagnostics != null) {
      diagnostics(
        SearchDiagnostics(
          candidates: selected.map((candidate) => candidate.evidence(_sourceLayer)),
          unembeddedCount: await _diagnosticMissingCount(userId, scope, anyLabelOf),
          degradations: _staleDegradations(staleCount),
        ),
      );
    }
    return List.unmodifiable(selected.map((candidate) => candidate.scoredResult));
  }

  /// Counts current chunks without an exact content and model match.
  Future<int> missingCount({required String userId}) {
    _validateUserId(userId);
    return _inventory.missingCount(userId: userId, modelFingerprint: _embeddingProvider.modelFingerprint);
  }

  Future<List<SearchResult>> _fallback(
    List<SearchResult> lexical,
    String userId,
    int limit,
    FullTextSearchScope? scope,
    DomainLabels? anyLabelOf,
    SearchDiagnosticsSink? diagnostics, {
    required String reason,
    List<MemorySearchDegradation> degradations = const [],
  }) async {
    final fallbackDegradations = [...degradations, MemorySearchDegradation(layer: _sourceLayer, reason: reason)];
    final candidates = [
      for (var index = 0; index < lexical.length; index++)
        _FusedCandidate(result: lexical[index], keywordRank: index + 1),
    ];
    List<_FusedCandidate> current;
    try {
      current = await _authenticateCandidates(candidates, userId, scope, anyLabelOf);
    } on Object {
      current = const [];
      if (reason != 'vectorAuthenticationFailure') {
        fallbackDegradations.add(MemorySearchDegradation(layer: _sourceLayer, reason: 'vectorAuthenticationFailure'));
      }
    }
    final selected = current.take(limit).toList(growable: false);
    if (diagnostics != null) {
      diagnostics(
        SearchDiagnostics(
          candidates: selected.map((candidate) => candidate.evidence(_sourceLayer)),
          unembeddedCount: await _diagnosticMissingCount(userId, scope, anyLabelOf),
          degradations: fallbackDegradations,
        ),
      );
    }
    return List.unmodifiable(selected.map((candidate) => candidate.result));
  }

  Future<List<_FusedCandidate>> _authenticateCandidates(
    List<_FusedCandidate> candidates,
    String userId,
    FullTextSearchScope? scope,
    DomainLabels? anyLabelOf,
  ) async {
    final chunks = await _selectedChunks(
      candidates.map((candidate) => candidate.result.id),
      userId: userId,
      scope: scope,
      anyLabelOf: anyLabelOf,
    );
    final currentByIdentity = {for (final chunk in chunks) chunk.identity: chunk};
    return [
      for (final candidate in candidates)
        if (currentByIdentity[VectorIdentity(documentId: candidate.result.id, chunkIndex: candidate.result.chunkIndex)]
            case final chunk? when chunk.text == candidate.result.chunk)
          _FusedCandidate(
            result: chunk.result(candidate.result.score),
            keywordRank: candidate.keywordRank,
            vectorRank: candidate.vectorRank,
          ),
    ];
  }

  List<MemorySearchDegradation> _staleDegradations(int staleCount) => [
    if (staleCount > 0) MemorySearchDegradation(layer: _sourceLayer, reason: 'staleVector', omittedCount: staleCount),
  ];

  static List<SearchResult> _deduplicate(List<SearchResult> results, int limit) {
    final seen = <VectorIdentity>{};
    return [
      for (final result in results.take(limit))
        if (seen.add(VectorIdentity(documentId: result.id, chunkIndex: result.chunkIndex))) result,
    ];
  }

  Future<List<_CorpusChunk>> _selectedChunks(
    Iterable<String> documentIds, {
    required String userId,
    FullTextSearchScope? scope,
    DomainLabels? anyLabelOf,
  }) async {
    if (scope == null && anyLabelOf == null) {
      final snapshot = await _inventory.selected(documentIds, userId: userId);
      return snapshot.chunks;
    }
    final ids = documentIds.toSet().toList(growable: false);
    if (ids.isEmpty) return const [];
    final documents = await (_lexicalIndex as ScopedFullTextIndex).fetchScoped(
      ids,
      userId: userId,
      scope: scope,
      anyLabelOf: anyLabelOf,
    );
    final byId = {for (final document in documents) document.id: document};
    return [
      for (final id in ids)
        if (byId[id] case final document?) ..._CurrentCorpusInventory._chunks(document),
    ];
  }

  Future<int?> _diagnosticMissingCount(String userId, FullTextSearchScope? scope, DomainLabels? anyLabelOf) {
    // Evidence callers use candidate and degradation diagnostics, without inspecting the whole inventory.
    if (_sourceLayer == 'evidence' || scope != null || anyLabelOf != null) return Future<int?>.value();
    return _inventory.diagnosticMissingCount(userId: userId, modelFingerprint: _embeddingProvider.modelFingerprint);
  }
}

final class _FusedCandidate {
  new({required this.result, this.keywordRank, this.vectorRank});

  final SearchResult result;
  final int? keywordRank;
  int? vectorRank;

  double get keywordContribution => keywordRank == null ? 0 : _keywordWeight / (_rrfK + keywordRank!);
  double get vectorContribution => vectorRank == null ? 0 : _vectorWeight / (_rrfK + vectorRank!);
  double get fusedScore => keywordContribution + vectorContribution;

  SearchResult get scoredResult => SearchResult(
    id: result.id,
    chunk: result.chunk,
    chunkIndex: result.chunkIndex,
    metadata: result.metadata,
    timestamp: result.timestamp,
    score: -fusedScore,
  );

  SearchRankEvidence evidence(String sourceLayer) => SearchRankEvidence(
    documentId: result.id,
    chunkIndex: result.chunkIndex,
    keywordRank: keywordRank,
    vectorRank: vectorRank,
    keywordContribution: keywordContribution,
    vectorContribution: vectorContribution,
    fusedScore: fusedScore,
    sourceLayer: sourceLayer,
  );
}

int _compareCandidates(_FusedCandidate left, _FusedCandidate right) {
  final byScore = right.fusedScore.compareTo(left.fusedScore);
  if (byScore != 0) return byScore;
  final byKeywordRank = _compareRank(left.keywordRank, right.keywordRank);
  if (byKeywordRank != 0) return byKeywordRank;
  final byVectorRank = _compareRank(left.vectorRank, right.vectorRank);
  if (byVectorRank != 0) return byVectorRank;
  final byDocument = left.result.id.compareTo(right.result.id);
  return byDocument != 0 ? byDocument : left.result.chunkIndex.compareTo(right.result.chunkIndex);
}

int _compareRank(int? left, int? right) {
  if (left == null && right != null) return 1;
  if (left != null && right == null) return -1;
  return (left ?? 0).compareTo(right ?? 0);
}

bool _validVector(List<double> vector) => vector.isNotEmpty && vector.every((value) => value.isFinite);

String _validateSourceLayer(String sourceLayer) {
  if (!const {'memory', 'conversation', 'evidence'}.contains(sourceLayer)) {
    throw ArgumentError.value(sourceLayer, 'sourceLayer', 'must be memory, conversation or evidence');
  }
  return sourceLayer;
}

void _validateUserId(String userId) {
  if (userId.isEmpty) throw ArgumentError.value(userId, 'userId', 'must not be empty');
}
