part of 'session_findings.dart';

enum MemoryReviewStatus { pending, unavailable, sourceChanged, baseChanged, outcomeUnknown, saved, rejected, invalid }

enum MemoryReviewAction { approve, reject, check }

final class const MemoryReviewDecision(
  final MemoryReviewStatus status, {
  final Map<String, Object?>? receipt,
  final bool? searchCurrent,
}) {
  Map<String, Object?> toJson() => {
    'status': status.name,
    'receipt': ?receipt,
    if (status == MemoryReviewStatus.saved) 'search_current': searchCurrent ?? false,
  };
}

typedef _ReviewContext = ({
  _Source source,
  MemoryCorpusService corpus,
  Map<String, dynamic> store,
  Map<String, dynamic> record,
  PrivateFindingsReview review,
});

final class _ReviewChanged implements Exception {
  const new();
}

extension SessionFindingsReview on SessionFindings {
  static const _unavailable = MemoryReviewDecision(MemoryReviewStatus.unavailable);
  static const _pending = MemoryReviewDecision(MemoryReviewStatus.pending);
  static const _unknown = MemoryReviewDecision(MemoryReviewStatus.outcomeUnknown);

  Future<Map<String, Object?>?> reviewDetail(String id, String reviewId, {String? principal}) async {
    return _readReview(() async {
      final selected = await _reviewContext(id, reviewId, principal);
      if (selected == null) return null;
      final status = await _reviewStatus(selected);
      if (status.status == MemoryReviewStatus.unavailable) return null;
      final showEvidence = await _reviewOriginalsMatch(selected);
      if (!showEvidence && status.status != MemoryReviewStatus.saved || !await _reviewStillVisible(selected)) {
        return null;
      }
      final summary = showEvidence ? _summaryForReview(selected) : null;
      return {
        if (showEvidence)
          ...selected.review.toJson()
        else ...{
          'id': selected.review.id,
          'session_id': selected.review.sourceSession,
          'principal': selected.review.principal,
          'base_revision': selected.review.baseRevision,
          'changes': const [],
        },
        ...status.toJson(),
        if (status.status == MemoryReviewStatus.outcomeUnknown)
          'operation_id': ?await messages.conversations?.pendingReview(selected.review.principal),
        'decision': _decisionFor(selected.review),
        'source_title': selected.source.session.title ?? 'Original conversation',
        // Only a resumed conversation can prepare the fresh review a stale one needs.
        if (SessionFindings._isArchived(selected.source)) 'archived': true,
        'summary': summary,
      };
    });
  }

  Future<SessionSummary?> openPrivateNote(String id, String summaryId, String principal) => _readReview(() async {
    final source = await _source(id, null);
    if (source == null || source.principal != principal) return null;
    final corpus = corpusFor(source.session);
    if (corpus == null) return null;
    final opened = await _open(id, summaryId, null);
    if (opened == null ||
        !SessionFindings._sameSource(source, opened.$1) ||
        !identical(corpusFor(opened.$1.session), corpus)) {
      return null;
    }
    final summary = opened.$2['summary'] as Map<String, dynamic>;
    return summary['review_id'] == null ? SessionSummary.fromJson(summary, reviewId: null) : null;
  });

  /// Each entry is resolved as its current source and corpus before contributing to counts or pages.
  Future<({int pending, bool hasNext, List<Map<String, Object?>> rows})> reviewQueue(
    String principal, {
    required int page,
    required int pageSize,
  }) async {
    if (messages.conversations case final store?) {
      return _storedQueue(store, principal, page, pageSize);
    }
    final rows = <Map<String, Object?>>[];
    for (final session in await sessions.listSessions()) {
      if (SessionService.persistedPrincipal(session) != principal) continue;
      final visible = await _readReview(() async {
        final source = await _reviewSource(session.id);
        if (source == null || source.principal != principal || corpusFor(source.session) == null) return null;
        final store = await _read(source);
        final reviews = SessionFindings._section(store, 'reviews');
        final summaryIds = reviews.values.map((entry) => (entry as Map)['summary_id']).toSet();
        final results = <Map<String, Object?>>[];
        for (final entry in reviews.entries) {
          final selected = await _reviewContext(session.id, entry.key, principal);
          if (selected == null) continue;
          final status = (await _reviewStatus(selected)).status;
          if (status == MemoryReviewStatus.unavailable) continue;
          final reversal = status == MemoryReviewStatus.saved ? await _savedReversal(selected) : null;
          if (!await _reviewStillVisible(selected)) continue;
          results.add({
            'id': entry.key,
            'session_id': session.id,
            'title': session.title ?? 'Original conversation',
            'created_at': selected.record['created_at'] ?? session.updatedAt.toIso8601String(),
            'status': status.name,
            'changes': selected.review.changes.length,
            if (reversal?.status == MemoryReversalStatus.reversed) 'reversal': 'reversed',
          });
        }
        // A linked preview and its handoff belong to one row, even across overlapping prepares.
        for (final entry in SessionFindings._section(store, 'summaries').entries.toList().reversed) {
          final summary = (entry.value as Map)['summary'] as Map<String, dynamic>;
          if (summaryIds.contains(entry.key) || summary['review_id'] != null) continue;
          if (await openPrivateNote(session.id, entry.key, principal) case final note? when note.findings.isNotEmpty) {
            results.add({
              'id': entry.key,
              'session_id': session.id,
              'title': "${session.title ?? 'Original conversation'} · exchanges ${note.first}–${note.last}",
              'created_at': (entry.value as Map)['created_at'] ?? session.updatedAt.toUtc().toIso8601String(),
              'status': 'notes',
              'changes': 0,
            });
          }
        }
        return results;
      });
      if (visible != null) rows.addAll(visible);
    }
    rows.sort((a, b) => (b['created_at'] as String).compareTo(a['created_at'] as String));
    final offset = (page - 1) * pageSize;
    return (
      pending: rows.where((row) => row['status'] != 'saved' && row['status'] != 'notes').length,
      hasNext: rows.length > offset + pageSize,
      rows: rows.skip(offset).take(pageSize).toList(),
    );
  }

  Future<MemoryReviewDecision> decideReview(
    String id,
    String reviewId,
    MemoryReviewAction action,
    String decision, {
    String? principal,
  }) async {
    final result = await _readReview(
      () => mutations.run(
        id,
        () => TurnCompletion.withSettlement(messages, id, () async {
          final selected = await _reviewContext(id, reviewId, principal);
          if (selected == null) return _unavailable;
          if (_decisionFor(selected.review) != decision) return const MemoryReviewDecision(MemoryReviewStatus.invalid);
          if (action == MemoryReviewAction.reject) return _rejectReview(selected);
          final state = await _reviewStatus(selected);
          if (state.status != MemoryReviewStatus.pending || action == MemoryReviewAction.check) return state;
          return _approveReview(selected);
        }),
      ),
    );
    return result ?? _unknown;
  }

  Future<_ReviewContext?> _reviewContext(String id, String reviewId, String? principal) async {
    final source = await _reviewSource(id);
    if (source == null || source.principal == null || (principal != null && principal != source.principal)) return null;
    final corpus = corpusFor(source.session);
    if (corpus == null) return null;
    final store = await _read(source, selectedId: reviewId);
    final record = _storedReview(store, reviewId);
    if (record == null) return null;
    final review = PrivateFindingsReview.fromJson(record);
    if (review.sourceSession != id ||
        review.lifetime != source.state.lifetime ||
        review.principal != source.principal) {
      return null;
    }
    if (messages.conversations != null && !corpus.matchesReviewCollection(review.baseCollection)) return null;
    return (source: source, corpus: corpus, store: store, record: record, review: review);
  }

  Map<String, dynamic>? _storedReview(Map<String, dynamic> store, String reviewId) =>
      (store['reviews'] as Map<String, dynamic>?)?[reviewId] as Map<String, dynamic>?;

  bool _sameReviewDestination(_ReviewContext selected, _Source? source) =>
      SessionFindings._sameSource(selected.source, source) && identical(corpusFor(source!.session), selected.corpus);

  Future<bool> _reviewStillVisible(_ReviewContext selected) async {
    final current = await _reviewContext(selected.review.sourceSession, selected.review.id, selected.review.principal);
    return current != null &&
        jsonEncode(current.record) == jsonEncode(selected.record) &&
        _sameReviewDestination(selected, current.source);
  }

  Future<ScopedOriginals?> _reviewOriginals(_ReviewContext selected) => _verifiedOriginals(
    selected.source,
    null,
    selected.review.versions,
    after: selected.record['position'] as int?,
    through: selected.review.reviewedPosition,
  );

  Future<bool> _reviewOriginalsMatch(_ReviewContext selected) async {
    final originals = await _reviewOriginals(selected);
    final source = await _reviewSource(selected.review.sourceSession);
    return originals != null && _sameReviewDestination(selected, source);
  }

  Map<String, dynamic>? _summaryForReview(_ReviewContext selected) =>
      (SessionFindings._section(selected.store, 'summaries')[selected.record['summary_id']] as Map?)?['summary']
          as Map<String, dynamic>?;

  static String _decisionFor(PrivateFindingsReview review) =>
      sha256.convert(utf8.encode(jsonEncode(['owner', review.toJson()]))).toString();

  Future<MemoryReviewDecision?> _approvalReceipt(_ReviewContext selected) async {
    final record = selected.record['approval'] as Map<String, dynamic>?;
    if (record == null) return null;
    final sealed = await _readReview(() => _witnessed(selected, record));
    if (sealed == null) return _unknown;
    if (!sealed) return null;
    final searchCurrent = await _readReview(() async => await projectionCurrent?.call(selected.source.session));
    final source = await _reviewSource(selected.review.sourceSession);
    if (!_sameReviewDestination(selected, source)) return _unavailable;
    return MemoryReviewDecision(
      MemoryReviewStatus.saved,
      receipt: record['visible'] as Map<String, dynamic>,
      searchCurrent: searchCurrent,
    );
  }

  String _receiptWitness(Map<String, dynamic> record) => PostgresConversations.reviewWitness(record);

  Future<bool?> _witnessed(_ReviewContext selected, Map<String, dynamic> record) async {
    final witness = _receiptWitness(record);
    final store = messages.conversations;
    if (store == null) return selected.corpus.hasCommitWitness(selected.review.baseCollection, witness);
    return store.resolveReview(selected.corpus, record['witness_nonce'] as String, witness);
  }

  Future<MemoryReviewDecision> _reviewStatus(_ReviewContext selected) async {
    final receipt = await _approvalReceipt(selected);
    if (receipt != null) return receipt;
    if (await messages.conversations?.pendingReview(selected.review.principal) != null) return _unknown;
    if (!await _reviewOriginalsMatch(selected)) return _unavailable;
    final status = await _sourceDecisionStatus(selected);
    if (status != MemoryReviewStatus.pending) return MemoryReviewDecision(status);
    final base = await selected.corpus.selectDocuments(include: (_, _) => false);
    return base.collectionRevision == selected.review.baseRevision &&
            base.corpus.index.metadata.collectionId == selected.review.baseCollection
        ? _pending
        : const MemoryReviewDecision(MemoryReviewStatus.baseChanged);
  }

  Future<MemoryReviewStatus> _sourceDecisionStatus(_ReviewContext selected) async {
    final source = await _reviewSource(selected.review.sourceSession);
    if (!_sameReviewDestination(selected, source)) return MemoryReviewStatus.unavailable;
    try {
      final latest = await _originals(source!, after: selected.review.reviewedPosition);
      if (!_sameReviewDestination(selected, await _reviewSource(source.session.id))) {
        return MemoryReviewStatus.unavailable;
      }
      if (!latest.completeAfter ||
          latest.exchanges.any((exchange) => exchange.position > selected.review.reviewedPosition)) {
        return MemoryReviewStatus.sourceChanged;
      }
    } on StateError {
      return MemoryReviewStatus.sourceChanged;
    } on FormatException {
      return MemoryReviewStatus.sourceChanged;
    }
    return MemoryReviewStatus.pending;
  }

  Future<MemoryReviewDecision> _rejectReview(_ReviewContext selected) async {
    final receipt = await _approvalReceipt(selected);
    if (receipt != null) return receipt;
    final evidence = _reviewEvidence(selected.source, selected.review.changes, selected.review.versions);
    final rejected = SessionFindings._section(selected.store, 'rejected')
      ..[evidence.set] = true
      ..addEntries(evidence.members.map((key) => MapEntry(key, true)));
    final reviews = SessionFindings._section(selected.store, 'reviews')..remove(selected.review.id);
    // A scheduled and a requested preview may already contain the same rejected change.
    for (final entry in reviews.entries.toList()) {
      final record = entry.value as Map<String, dynamic>;
      if (record['approval'] == true) continue;
      if (record['member_digests'] case final List<dynamic> digests) {
        final candidate = (set: record['evidence'] as String, members: digests.cast<String>());
        if (record['approval'] == null && candidate.rejectedBy(rejected)) reviews.remove(entry.key);
        continue;
      }
      final other = PrivateFindingsReview.fromJson(record);
      final candidate = _reviewEvidence(selected.source, other.changes, other.versions);
      if (!candidate.rejectedBy(rejected)) continue;
      final prior = await _approvalReceipt((
        source: selected.source,
        corpus: selected.corpus,
        store: selected.store,
        record: record,
        review: other,
      ));
      if (prior == null) reviews.remove(entry.key);
    }
    // Retire the decision, leaving the original Session summary source links authorized separately.
    return await _writeReview(selected, reviews, rejected: rejected)
        ? const MemoryReviewDecision(MemoryReviewStatus.rejected)
        : _unavailable;
  }

  Future<bool> _writeReview(
    _ReviewContext selected,
    Map<String, dynamic> reviews, {
    Map<String, dynamic>? rejected,
  }) async {
    if (!await _reviewOriginalsMatch(selected)) return false;
    return _saveReviewArtifact(selected, reviews, rejected: rejected);
  }

  Future<bool> _saveReviewArtifact(
    _ReviewContext selected,
    Map<String, dynamic> reviews, {
    Map<String, dynamic>? rejected,
  }) => sessions.writeConversationArtifact(
    selected.review.sourceSession,
    selected.review.lifetime,
    SessionFindings._kind,
    generation: selected.store['generation'] as String?,
    next: {...selected.store, 'generation': SessionFindings._uuid.v4(), 'reviews': reviews, 'rejected': ?rejected},
    stillAllowed: () => true,
    archived: SessionFindings._isArchived(selected.source),
  );

  Future<MemoryReviewDecision> _approveReview(_ReviewContext selected) async {
    final review = selected.review;
    final operations = [
      for (final (index, change) in review.changes.indexed)
        <String, Object?>{
          'kind': change.entryId == null ? 'add' : 'revise',
          'correlationId': index.toString(),
          'topic': change.topic,
          'content': change.after,
          if (change.entryId != null) ...{
            'targetId': change.entryId,
            'expectedEntryRevision': change.entryRevision,
            'state': 'active',
          },
        },
    ];
    final bound = (selected.record['included_ids'] as List?)?.cast<String>().toSet() ?? const <String>{};
    var refused = MemoryReviewStatus.invalid;
    Map<String, dynamic>? recorded;
    final applier = MemoryApplyService(corpus: selected.corpus, reconcileIndex: (_, _, _, _, _) {});
    try {
      final result = await applier.apply(
        {'expectedRevision': review.baseRevision, 'operations': operations},
        userId: review.principal,
        provenance: MemorySourceRef(
          sourceLocator: 'private-memory-review',
          caller: 'owner',
          sessionRef: review.sourceSession,
          audiencePrincipal: review.principal,
        ),
        decision: MemoryApplyDecision(
          collectionId: review.baseCollection,
          includedIds: bound,
          seal: (current, replacement, results) async {
            final visible = {
              'proposal_id': review.id,
              'committed_revision': review.baseRevision + 1,
              'effective_changes': results.values.where((row) => row['outcome'] == 'changed').length,
            };
            final before = {
              for (final topic in current.topics)
                for (final row in topic.entries) row.id: row,
            };
            final after = {
              for (final topic in replacement.topics)
                for (final row in topic.entries) row.id: row,
            };
            final inverse = <Map<String, Object?>>[];
            for (final (index, change) in review.changes.indexed) {
              final prior = before[change.entryId];
              if (change.entryId != null &&
                  (prior == null || prior.content != change.before || !prior.provenance.canReuseIn(review.principal))) {
                throw const _ReviewChanged();
              }
              final mapped = results[index.toString()]!;
              if (mapped['outcome'] != 'changed') continue;
              final installed = after[mapped['entryId']];
              if (installed == null) throw const _ReviewChanged();
              inverse.add({
                'entry_id': installed.id,
                'entry_revision': installed.revision,
                'entry_fingerprint': _reviewEntryFingerprint(installed),
                if (prior != null) 'before': _reviewEntryEncoding(prior),
              });
            }
            final sealed = <String, dynamic>{
              'decision': _decisionFor(review),
              'witness_nonce': SessionFindings._uuid.v4(),
              'visible': visible,
              'inverse': inverse,
            };
            final reviews = SessionFindings._section(selected.store, 'reviews')
              ..[review.id] = {...selected.record, 'approval': sealed};
            if (!await _writeReview(selected, reviews)) {
              refused = MemoryReviewStatus.unavailable;
              throw const _ReviewChanged();
            }
            recorded = sealed;
            return _receiptWitness(sealed);
          },
          beforeMarker: () async {
            refused = await _reviewOriginalsMatch(selected)
                ? await _sourceDecisionStatus(selected)
                : MemoryReviewStatus.unavailable;
            if (refused != MemoryReviewStatus.pending) throw const _ReviewChanged();
          },
        ),
      );
      if (recorded case final witness?) {
        final approval = await _approvalReceipt((
          source: selected.source,
          corpus: selected.corpus,
          store: selected.store,
          record: {...selected.record, 'approval': witness},
          review: review,
        ));
        if (approval != null) return approval;
      }
      if (result['canonicalOutcome'] == 'conflict') return const MemoryReviewDecision(MemoryReviewStatus.baseChanged);
      return MemoryReviewDecision(refused == MemoryReviewStatus.pending ? MemoryReviewStatus.invalid : refused);
    } on MemoryCorpusSimulatedCrash {
      return _unknown;
    }
  }

  Future<T?> _readReview<T>(Future<T?> Function() operation) async {
    try {
      return await operation();
    } on Exception {
      return null;
    } on StateError {
      return null;
    }
  }
}

String _reviewEntryEncoding(CanonicalMemoryEntry entry) =>
    const MemoryMarkdownCodec().render(MemoryTopicDocument(topic: entry.topic, entries: [entry]));

String _reviewEntryFingerprint(CanonicalMemoryEntry entry) =>
    sha256.convert(utf8.encode(_reviewEntryEncoding(entry))).toString();

// Check a private copy before dispatch, then the current records when committing.
// An approval may be awaiting crash recovery. Never evict its receipt or inverse.
bool _makeReviewRoom(Map<String, dynamic> reviews, int through, MemoryCurationSnapshot comparison) {
  if (reviews.length < SessionFindings._maxReviews) return true;
  for (final entry in reviews.entries) {
    final record = entry.value as Map;
    if (record['approval'] != null) continue;
    if ((record['reviewed_position'] as int) < through ||
        record['base_collection'] == comparison.index.metadata.collectionId &&
            (record['base_revision'] as int) < comparison.collectionRevision) {
      reviews.remove(entry.key);
      return true;
    }
  }
  return false;
}

typedef _ReviewEvidence = ({String set, Iterable<String> members});

extension on _ReviewEvidence {
  bool rejectedBy(Map<String, dynamic> rejected) => rejected.containsKey(set) || members.any(rejected.containsKey);
}

_ReviewEvidence _reviewEvidence(_Source source, List<FindingsChange> changes, Map<String, String> versions) {
  String digest(Iterable<String> refs, {FindingsChange? change}) {
    final sorted = refs.toSet().toList()..sort();
    final identity = [
      source.principal,
      source.state.lifetime,
      if (change != null) [change.topic, change.entryId, change.after],
      for (final id in sorted) [id, versions[id]],
    ];
    return sha256.convert(utf8.encode(jsonEncode(identity))).toString();
  }

  // Grouping and explanatory text can vary without changing the proposed write.
  return (
    set: digest(changes.expand((row) => row.sources)),
    members: changes.map((row) => digest(row.sources, change: row)),
  );
}
