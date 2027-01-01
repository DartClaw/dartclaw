part of 'session_findings.dart';

enum MemoryReversalStatus { preview, blocked, reversed, unavailable, outcomeUnknown }

final class const MemoryReversal(
  final MemoryReversalStatus status, {
  final String? principal,
  final int? base,
  final String? decision,
  final List<Map<String, Object?>>? changes,
  final Map<String, Object?>? receipt,
  final bool? searchCurrent,
}) {
  Map<String, Object?> toJson() => {
    'status': status.name,
    'audience': ?principal,
    'base_revision': ?base,
    'decision': ?decision,
    'changes': ?changes,
    'receipt': ?receipt,
    'search_current': ?searchCurrent,
  };
}

typedef _InverseEntry = ({String id, int revision, String fingerprint, CanonicalMemoryEntry? restore});
typedef _InverseBase = ({
  List<({CanonicalMemoryEntry current, _InverseEntry target})> entries,
  int revision,
  String fingerprint,
  bool matches,
});

extension SessionFindingsReversal on SessionFindings {
  static const _unavailableReversal = MemoryReversal(MemoryReversalStatus.unavailable);
  static const _unknownReversal = MemoryReversal(MemoryReversalStatus.outcomeUnknown);

  Future<MemoryReversal> reviewReversal(
    String id,
    String reviewId, {
    required String principal,
    String? decision,
  }) async {
    Future<MemoryReversal> handle() async {
      final selected = await _reviewContext(id, reviewId, principal);
      if (selected == null) return _unavailableReversal;
      final approval = selected.record['approval'];
      if (approval is! Map<String, dynamic>) return _unavailableReversal;
      final approvalWitness = _receiptWitness(approval);
      if (await _witnessed(selected, approval) != true) {
        return _unavailableReversal;
      }
      if (await _savedReversal(selected, decision: decision) case final saved?) return saved;
      if (await messages.conversations?.pendingReview(selected.review.principal) != null) return _unknownReversal;
      final inverse = _inverseEntries(approval['inverse'], selected.review.principal);
      if (inverse == null || inverse.isEmpty) return _unavailableReversal;
      final base = await _inverseBase(selected, inverse);
      if (!await _reviewStillVisible(selected)) return _unavailableReversal;
      if (base == null) return const MemoryReversal(MemoryReversalStatus.blocked);
      final identity = sha256
          .convert(
            utf8.encode(
              jsonEncode([
                'reverse',
                SessionFindingsReview._decisionFor(selected.review),
                approvalWitness,
                base.revision,
                base.fingerprint,
              ]),
            ),
          )
          .toString();
      final blocked = !base.matches || decision != null && decision != identity;
      final changes = _reversalChanges(base, blocked: blocked);
      if (blocked || decision == null) {
        return MemoryReversal(
          blocked ? MemoryReversalStatus.blocked : MemoryReversalStatus.preview,
          principal: principal,
          base: base.revision,
          decision: blocked ? null : identity,
          changes: changes,
        );
      }
      return _reverseApproved(selected, inverse, base, identity);
    }

    return await _readReview(() => decision == null ? handle() : mutations.run(id, handle)) ?? _unknownReversal;
  }

  Future<MemoryReversal?> _savedReversal(_ReviewContext selected, {String? decision}) async {
    final recorded = selected.record['reversal'];
    if (recorded == null) return null;
    if (recorded is! Map<String, dynamic>) return _unknownReversal;
    final receipt = recorded['visible'];
    final recordedDecision = recorded['decision'];
    if (receipt is! Map<String, dynamic> || recordedDecision is! String) return _unknownReversal;
    final outcome = await _witnessed(selected, recorded);
    if (outcome == null) return _unknownReversal;
    if (!outcome) {
      if (messages.conversations != null) selected.record.remove('reversal');
      return null;
    }
    final searchCurrent = await _readReview(() async => await projectionCurrent?.call(selected.source.session));
    if (!await _reviewStillVisible(selected) || decision != null && decision != recordedDecision) {
      return _unavailableReversal;
    }
    return MemoryReversal(MemoryReversalStatus.reversed, receipt: receipt, searchCurrent: searchCurrent ?? false);
  }

  List<_InverseEntry>? _inverseEntries(Object? raw, String principal) {
    if (raw is! List) return null;
    final seen = <String>{};
    final result = <_InverseEntry>[];
    for (final row in raw) {
      if (row
          case {
            'entry_id': final String id,
            'entry_revision': final int revision,
            'entry_fingerprint': final String fingerprint,
          }
          when seen.add(id)) {
        CanonicalMemoryEntry? restore;
        if (row['before'] case final String markdown) {
          final document = const MemoryMarkdownCodec().parse(markdown);
          if (document is! MemoryTopicDocument || document.entries.length != 1) return null;
          restore = document.entries.single;
          if (restore.id != id || restore.revision + 1 != revision || !restore.provenance.canReuseIn(principal)) {
            return null;
          }
        } else if (row['before'] != null) {
          return null;
        }
        result.add((id: id, revision: revision, fingerprint: fingerprint, restore: restore));
      } else {
        return null;
      }
    }
    return result;
  }

  Future<_InverseBase?> _inverseBase(_ReviewContext selected, List<_InverseEntry> inverse) async {
    final manifest = await selected.corpus.manifest();
    final entries = <({CanonicalMemoryEntry current, _InverseEntry target})>[];
    var matches = true;
    for (final target in inverse) {
      final current = await selected.corpus.selectReusableRecord(target.id, principal: selected.review.principal);
      if (current == null) continue;
      if (current.fingerprint != manifest.fingerprint ||
          current.corpus.index.metadata.collectionId != selected.review.baseCollection) {
        return null;
      }
      final active = current.corpus.topics
          .expand((topic) => topic.entries)
          .where((entry) => entry.id == target.id)
          .firstOrNull;
      final entry = active ?? current.corpus.archive?.entries.where((entry) => entry.id == target.id).firstOrNull;
      if (entry != null) entries.add((current: entry, target: target));
      matches =
          matches &&
          active != null &&
          active.revision == target.revision &&
          _reviewEntryFingerprint(active) == target.fingerprint;
    }
    if ((await selected.corpus.manifest()).fingerprint != manifest.fingerprint) return null;
    return (
      entries: entries,
      revision: manifest.collectionRevision,
      fingerprint: manifest.fingerprint,
      matches: matches && entries.length == inverse.length,
    );
  }

  List<Map<String, Object?>> _reversalChanges(_InverseBase base, {required bool blocked}) => [
    for (final (:current, :target) in base.entries)
      {
        'entry_id': current.id,
        'topic': current.topic,
        'current': current.content,
        'entry_revision': current.revision,
        if (!blocked) 'restore': ?target.restore?.content,
      },
  ];

  Future<MemoryReversal> _reverseApproved(
    _ReviewContext selected,
    List<_InverseEntry> inverse,
    _InverseBase base,
    String identity,
  ) async {
    final review = selected.review;
    final recorded = <String, dynamic>{
      'decision': identity,
      'witness_nonce': SessionFindings._uuid.v4(),
      'visible': {
        'committed_revision': base.revision + 1,
        'effective_changes': inverse.length,
        'restored_entries': inverse.where((target) => target.restore != null).length,
        'removed_entries': inverse.where((target) => target.restore == null).length,
      },
    };
    final witness = _receiptWitness(recorded);
    final operations = [
      for (final target in inverse)
        {
          'correlationId': target.id,
          'targetId': target.id,
          'expectedEntryRevision': target.revision,
          if (target.restore case final restore?) ...{
            'kind': 'revise',
            'topic': restore.topic,
            'content': restore.content,
            'state': 'active',
          } else ...{
            'kind': 'remove',
            'reason': 'Reversed private memory approval',
          },
        },
    ];
    var refused = false;
    final applier = MemoryApplyService(corpus: selected.corpus, reconcileIndex: (_, _, _, _, _) {});
    final result = await applier.apply(
      {'expectedRevision': base.revision, 'operations': operations},
      userId: review.principal,
      provenance: MemorySourceRef(
        sourceLocator: 'private-memory-reversal',
        caller: 'owner',
        sessionRef: review.sourceSession,
        audiencePrincipal: review.principal,
      ),
      decision: MemoryApplyDecision(
        collectionId: review.baseCollection,
        includedIds: inverse.map((entry) => entry.id).toSet(),
        restorations: {for (final entry in inverse) entry.id: ?entry.restore},
        seal: (_, _, changed) async {
          if (changed.length != inverse.length || changed.values.any((row) => row['outcome'] != 'changed')) {
            throw const _ReviewChanged();
          }
          final reviews = SessionFindings._section(selected.store, 'reviews')
            ..[review.id] = {...selected.record, 'reversal': recorded};
          if (!await _reviewStillVisible(selected) || !await _saveReviewArtifact(selected, reviews)) {
            refused = true;
            throw const _ReviewChanged();
          }
          return witness;
        },
        beforeMarker: () async {
          final current = await _reviewContext(review.sourceSession, review.id, review.principal);
          if (current == null ||
              !_sameReviewDestination(selected, current.source) ||
              jsonEncode(current.record['reversal']) != jsonEncode(recorded)) {
            refused = true;
            throw const _ReviewChanged();
          }
        },
      ),
    );
    if (refused) return _unavailableReversal;
    final current = await _reviewContext(review.sourceSession, review.id, review.principal);
    if (current == null || !_sameReviewDestination(selected, current.source)) return _unavailableReversal;
    final saved = await _savedReversal(current);
    if (saved != null) return saved;
    if (result['canonicalOutcome'] == 'conflict') {
      final refreshed = await _inverseBase(current, inverse);
      if (!await _reviewStillVisible(current)) return _unavailableReversal;
      return MemoryReversal(
        MemoryReversalStatus.blocked,
        principal: review.principal,
        base: refreshed?.revision,
        changes: refreshed == null ? null : _reversalChanges(refreshed, blocked: true),
      );
    }
    return _unknownReversal;
  }
}
