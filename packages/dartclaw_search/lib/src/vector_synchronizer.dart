part of 'hybrid_search.dart';

/// Counts one authenticated vector reconciliation.
final class VectorSynchronizationResult {
  /// Creates an immutable synchronization result.
  new({
    required this.embeddedCount,
    required this.reusedCount,
    required this.retiredCount,
    required this.unembeddedCount,
    Iterable<MemorySearchDegradation> degradations = const [],
  }) : degradations = List.unmodifiable(degradations) {
    for (final (name, value) in <(String, int)>[
      ('embeddedCount', embeddedCount),
      ('reusedCount', reusedCount),
      ('retiredCount', retiredCount),
      ('unembeddedCount', unembeddedCount),
    ]) {
      if (value < 0) throw ArgumentError.value(value, name, 'must not be negative');
    }
  }

  /// Newly embedded current chunks.
  final int embeddedCount;

  /// Current chunks retaining an exact vector.
  final int reusedCount;

  /// Obsolete vector records removed by the atomic mutation.
  final int retiredCount;

  /// Current chunks without an exact vector after the operation.
  final int unembeddedCount;

  /// Structured failures that left source data intact.
  final List<MemorySearchDegradation> degradations;
}

/// Reconciles a derived vector projection with its current lexical source.
final class VectorSynchronizer {
  /// Creates a synchronizer for one memory, conversation or evidence corpus.
  new({
    required FullTextIndex lexicalIndex,
    required VectorIndex vectorIndex,
    required EmbeddingProvider embeddingProvider,
    required String sourceLayer,
  }) : _vectorIndex = vectorIndex,
       _embeddingProvider = embeddingProvider,
       _sourceLayer = _validateSourceLayer(sourceLayer),
       _inventory = _CurrentCorpusInventory(lexicalIndex: lexicalIndex, vectorIndex: vectorIndex);

  final VectorIndex _vectorIndex;
  final EmbeddingProvider _embeddingProvider;
  final String _sourceLayer;
  final _CurrentCorpusInventory _inventory;

  static const _batchSize = 16;

  /// Reconciles only the supplied document identities, including retirements.
  Future<VectorSynchronizationResult> synchronize(Iterable<String> documentIds, {required String userId}) async {
    _validateUserId(userId);
    final ids = documentIds.toSet();
    if (ids.any((id) => id.isEmpty)) {
      throw ArgumentError.value(documentIds, 'documentIds', 'must not contain empty IDs');
    }
    return _reconcile(userId, ids);
  }

  /// Repairs an owner from committed lexical content, retaining completed batches on interruption.
  Future<VectorSynchronizationResult> rebuild({required String userId}) async {
    _validateUserId(userId);
    return _reconcile(userId, null);
  }

  Future<VectorSynchronizationResult> _reconcile(String userId, Set<String>? ids) async {
    Future<_CorpusSnapshot> read() =>
        ids == null ? _inventory.complete(userId: userId) : _inventory.selected(ids, userId: userId);
    final before = await read();
    if (!before.isComplete) {
      return VectorSynchronizationResult(
        embeddedCount: 0,
        reusedCount: 0,
        retiredCount: 0,
        unembeddedCount: before.expectedCount,
        degradations: [MemorySearchDegradation(layer: _sourceLayer, reason: 'sourceChanged')],
      );
    }
    final existing = await _vectorIndex.list(userId: userId, documentIds: ids);
    final model = _embeddingProvider.modelFingerprint;
    final retire = {
      for (final record in existing)
        VectorIdentity(documentId: record.documentId, chunkIndex: record.chunkIndex): record,
    };
    final reusable = <VectorIdentity, VectorRecord>{};
    final missing = <_CorpusChunk>[];
    for (final chunk in before.chunks) {
      final record = retire[chunk.identity];
      if (chunk.matches(record, model)) {
        reusable[chunk.identity] = retire.remove(chunk.identity)!;
      } else {
        missing.add(chunk);
      }
    }

    var embedded = 0;
    var retired = 0;
    VectorSynchronizationResult result({String? reason}) => VectorSynchronizationResult(
      embeddedCount: embedded,
      reusedCount: reusable.length,
      retiredCount: retired,
      unembeddedCount: before.expectedCount - reusable.length - embedded,
      degradations: [if (reason != null) MemorySearchDegradation(layer: _sourceLayer, reason: reason)],
    );
    int? dimension;

    Future<bool> unchanged(List<_CorpusChunk> batch) async {
      if (missing.length <= _batchSize) return before.sameContent(await read());
      final current = await _inventory.selected(batch.map((chunk) => chunk.identity.documentId), userId: userId);
      final hashes = {for (final chunk in current.chunks) chunk.identity: chunk.contentHash};
      return batch.every((chunk) => hashes[chunk.identity] == chunk.contentHash);
    }

    // Recheck the originals after each asynchronous provider call. The caller
    // binds this continuation to the same writer across every batch.
    do {
      final batch = missing.skip(embedded).take(_batchSize).toList(growable: false);
      if (embedded > 0 && (_embeddingProvider.modelFingerprint != model || !await unchanged(batch))) {
        return result(reason: 'sourceChanged');
      }
      List<List<double>> vectors;
      try {
        vectors = batch.isEmpty
            ? const []
            : await _embeddingProvider.embedDocuments([for (final chunk in batch) chunk.text]);
        if (!_validVectors(vectors, batch.length, dimension)) throw const FormatException('invalid document vectors');
        if (vectors.isNotEmpty) dimension ??= vectors.first.length;
      } on Object {
        if (ids != null && before.sameContent(await read())) {
          await _vectorIndex.upsert(const [], userId: userId, retire: retire.keys.toSet());
          retired += retire.length;
        }
        return result(reason: 'embeddingFailure');
      }
      if (_embeddingProvider.modelFingerprint != model || !await unchanged(batch)) {
        return result(reason: 'sourceChanged');
      }
      final records = <VectorIdentity, VectorRecord>{
        for (final (index, chunk) in batch.indexed)
          chunk.identity: VectorRecord(
            documentId: chunk.identity.documentId,
            chunkIndex: chunk.identity.chunkIndex,
            contentHash: chunk.contentHash,
            modelFingerprint: model,
            vector: vectors[index],
          ),
      };
      if (ids == null && missing.length <= _batchSize) {
        await _vectorIndex.replaceAll([
          for (final chunk in before.chunks) reusable[chunk.identity] ?? records[chunk.identity]!,
        ], userId: userId);
      } else if (records.isNotEmpty || retire.isNotEmpty) {
        await _vectorIndex.upsert(records.values, userId: userId, retire: retire.keys.toSet());
      }
      retired += retire.length;
      retire.clear();
      embedded += records.length;
    } while (embedded < missing.length);
    return result();
  }

  /// Counts current chunks without an exact content and model match.
  Future<int> missingCount({required String userId}) {
    _validateUserId(userId);
    return _inventory.missingCount(userId: userId, modelFingerprint: _embeddingProvider.modelFingerprint);
  }
}

bool _validVectors(List<List<double>> vectors, int expectedCount, int? dimension) {
  if (vectors.length != expectedCount) return false;
  for (final vector in vectors) {
    if (vector.isEmpty || vector.any((value) => !value.isFinite)) return false;
    dimension ??= vector.length;
    if (vector.length != dimension) return false;
  }
  return true;
}
