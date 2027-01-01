part of 'session_findings.dart';

extension _PostgresQueue on SessionFindings {
  Future<({int pending, bool hasNext, List<Map<String, Object?>> rows})> _storedQueue(
    PostgresConversations store,
    String principal,
    int page,
    int size,
  ) async {
    final results = <Map<String, Object?>>[];
    final candidates = await store.reviewHeaders(principal);
    final destinations =
        <String, ({Session source, MemoryCorpusService workspace, ({String id, int revision}) corpus})>{};
    var pending = 0;
    for (final item in candidates) {
      final id = item['session_id']! as String;
      if (!destinations.containsKey(id)) {
        final source = await _reviewSource(id);
        if (source == null || source.principal != principal || source.state.lifetime != item['lifetime']) continue;
        final corpus = corpusFor(source.session);
        if (corpus == null || !MemoryCorpusService.hasCanonicalState(workspaceDir: corpus.workspaceDir)) continue;
        final manifest = await _readReview(() => corpus.selectDocuments(include: (_, _) => false));
        if (manifest == null) continue;
        destinations[id] = (
          source: source.session,
          workspace: corpus,
          corpus: (id: manifest.corpus.index.metadata.collectionId, revision: manifest.collectionRevision),
        );
      }
      final (:source, :corpus, :workspace) = destinations[id]!;
      final record = jsonDecode(item['header'] as String) as Map;
      if (record['base_collection'] != corpus.id) continue;
      Future<bool> confirmed(String kind) async {
        final proof = await _readReview(
          () => workspace.reviewOutcome(corpus.id, item['${kind}_witness'] as String, item['${kind}_base'] as int),
        );
        return proof == true;
      }

      var title = source.title ?? 'Original conversation';
      var status = 'notes';
      if (item['kind'] == 'reviews') {
        status = switch (item['decision']) {
          'pending' => MemoryReviewStatus.outcomeUnknown,
          'committed' when await confirmed('saved') => MemoryReviewStatus.saved,
          'committed' => MemoryReviewStatus.outcomeUnknown,
          _ when item['latest'] != record['reviewed_position'] => MemoryReviewStatus.sourceChanged,
          _ when record['base_revision'] != corpus.revision => MemoryReviewStatus.baseChanged,
          _ => MemoryReviewStatus.pending,
        }.name;
        if (status != 'saved') pending++;
      } else {
        final summary = record['summary'] as Map;
        if (summary['review_id'] != null || (summary['findings'] as List).isEmpty) continue;
        title += ' · exchanges ${summary['first']}–${summary['last']}';
      }
      results.add({
        'title': title,
        'status': status,
        'changes': record['count'] ?? 0,
        'created_at': item['created_at'],
        'id': item['id'],
        'session_id': id,
        if (item['reversal'] == 'committed') 'reversal': await confirmed('reversed') ? 'reversed' : 'outcomeUnknown',
      });
    }
    final offset = (page - 1) * size;
    return (pending: pending, hasNext: results.length > offset + size, rows: results.skip(offset).take(size).toList());
  }
}
