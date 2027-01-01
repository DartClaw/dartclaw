import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show SchemaValidator;
import 'package:uuid/uuid.dart';

import '../concurrency/session_mutation_coordinator.dart';
import '../memory/conversation_memory_audience.dart';
import '../memory/memory_apply_service.dart';
import 'admitted_exchanges.dart' show originalMetadata;
import 'scoped_originals.dart';
import 'turn_completion.dart';

part 'session_findings_publication.dart';
part 'session_findings_contract.dart';
part 'session_findings_postgres.dart';
part 'session_findings_review.dart';
part 'session_findings_reversal.dart';

typedef FindChannelScope = String? Function(Session source, TurnProvenance provenance);
typedef _Source = ({Session session, ConversationState state, String? scope, String? principal});
typedef _Window = ({List<ScopedExchange> fresh, List<ScopedExchange> earlier, bool incomplete});
typedef _Validated = ({List<SessionFinding> findings, List<FindingsChange> changes, Map<String, dynamic>? publication});

/// One source owner for both requested handoffs and scheduled private findings.
final class SessionFindings {
  new({
    required this.sessions,
    required this.messages,
    required this.corpusFor,
    required this.extract,
    this.channelScope,
    this.projectionCurrent,
    SessionMutationCoordinator? mutations,
  }) : mutations = mutations ?? SessionMutationCoordinator();

  final SessionService sessions;
  final MessageService messages;
  final MemoryCorpusService? Function(Session) corpusFor;
  final ExtractFindings extract;
  final FindChannelScope? channelScope;
  final Future<bool> Function(Session)? projectionCurrent;
  final SessionMutationCoordinator mutations;
  static const _kind = ConversationArtifact.conversationFindings;
  static const _uuid = Uuid();
  static const _maxInput = 24 * 1024;
  static const _maxOutput = 8 * 1024;
  static const _maxNotes = 16;
  static const _maxReviews = 32;

  /// An explicit request examines recent exchanges unless a caller specifies its range.
  /// A scheduled request starts at the durable cursor and advances it with settlement.
  Future<FindingsOutcome> prepare(
    String sessionId, {
    TurnProvenance? provenance,
    int? after,
    int? through,
    bool scheduled = false,
    bool publicationReview = false,
    bool Function()? stillRunning,
    ExtractFindings? scheduledExtract,
  }) async {
    const unavailable = FindingsOutcome(FindingsStatus.unavailable);
    try {
      final source = await _source(sessionId, provenance);
      if (source == null || stillRunning?.call() == false) return unavailable;
      final previous = await _read(source);
      final scopeKey = source.scope ?? 'personal';
      final cursor = (previous['cursors'] as Map?)?[scopeKey] as int? ?? 0;
      final requested = scheduled ? cursor : after;
      var rangeBased = scheduled || messages.conversations != null;
      var originals = await _originals(
        source,
        after: rangeBased ? requested ?? 0 : null,
        recent: rangeBased && requested == null,
        through: through,
        stillReading: stillRunning,
      );
      if (!rangeBased && !originals.completeAfter) {
        try {
          originals = await _originals(
            source,
            after: requested ?? 0,
            through: through,
            recent: requested == null,
            stillReading: stillRunning,
          );
          rangeBased = true;
        } on Object catch (error) {
          if (error is! StateError && error is! FormatException) rethrow;
          // A byte-limited or undecodable tail leaves the rechecked prefix usable as an incomplete preview.
        }
      }
      final eligible = [
        for (final exchange in originals.exchanges)
          if (exchange.position > (requested ?? 0) && (through == null || exchange.position <= through)) exchange,
      ];
      if (eligible.isEmpty) {
        final complete = originals.completeAfter && (requested != null || originals.completeBefore);
        return complete ? const FindingsOutcome(FindingsStatus.empty) : unavailable;
      }
      final corpus = source.principal == null ? null : corpusFor(source.session);
      final comparison = await corpus?.curationSnapshot(
        principal: source.principal!,
        maxIndexBytes: 4 * 1024,
        maxEntries: 8,
        maxEntryBytes: 6 * 1024,
        includeObservations: false,
      );
      final comparisonValues = [
        for (final entry in comparison?.entries ?? const <CanonicalMemoryEntry>[])
          {'id': entry.id, 'topic': entry.topic, 'summary': entry.summary, 'value': entry.content},
      ];
      final allowPublicationDraft = publicationReview && !scheduled && source.scope != null;
      final window = _bound(
        originals,
        eligible,
        comparisonValues,
        recent: requested == null,
        publicationReview: allowPublicationDraft,
      );
      if (window.fresh.isEmpty) return unavailable;
      final supplied = [...window.earlier, ...window.fresh].expand((exchange) => exchange.originals).toList();
      final versions = {for (final original in supplied) original.id: original.version};
      final rangeStart = rangeBased ? requested ?? window.fresh.first.position - 1 : null;
      final last = window.fresh.last.position;
      if (comparison != null && !_makeReviewRoom(_section(previous, 'reviews'), last, comparison)) {
        return const FindingsOutcome(FindingsStatus.reviewLimit);
      }
      final input = _input(
        window.fresh,
        window.earlier,
        comparison == null ? null : comparisonValues,
        allowPublicationDraft,
      );
      int? skippedAfter = originals.completeAfter
          ? originals.exchanges.where((exchange) => exchange.position > last).length
          : null;

      bool liveGrant() =>
          stillRunning?.call() != false &&
          (provenance == null || channelScope?.call(source.session, provenance) == source.scope);
      Future<bool> recheck() async {
        if (!liveGrant()) return false;
        final verified = await _verifiedOriginals(
          source,
          provenance,
          versions,
          context: true,
          after: rangeStart,
          through: scheduled ? originals.exchanges.last.position : last,
          stillReading: stillRunning,
        );
        if (verified == null || !liveGrant()) return false;
        if (!scheduled) return true;
        // A late completion can invalidate even a nonzero count. Verify the
        // sampled tail without moving the cursor beyond the reviewed prefix.
        skippedAfter = verified.completeAfter
            ? verified.exchanges.where((exchange) => exchange.position > last).length
            : null;
        return verified.exchanges.where((exchange) => exchange.position > cursor && exchange.position <= last).length ==
            window.fresh.length;
      }

      final extraction = await (scheduledExtract ?? extract)(source.session, source.state, input, provenance, recheck);
      final payload = extraction.payload;
      if (payload == null) {
        return FindingsOutcome(
          extraction.unavailable ? FindingsStatus.unavailable : FindingsStatus.failed,
          extraction: extraction,
        );
      }
      final values = _validate(payload, versions, comparison);
      if (values == null || (!allowPublicationDraft && values.publication != null)) {
        return FindingsOutcome(FindingsStatus.failed, extraction: extraction);
      }
      final outcome = await mutations.run(sessionId, () async {
        if (!await recheck()) return null;
        final store = await _read(source);
        final summaries = _section(store, 'summaries');
        final reviews = _section(store, 'reviews');
        final rejected = _section(store, 'rejected');
        final cursors = _section(store, 'cursors');
        if (scheduled && (cursors[scopeKey] ?? 0) != cursor) return null;
        final id = _uuid.v4();
        String? reviewId;
        var createdReview = false;
        if (values.changes.isNotEmpty && comparison != null && source.principal != null) {
          final evidence = _reviewEvidence(source, values.changes, versions);
          if (!evidence.rejectedBy(rejected)) {
            final matching = reviews.values
                .cast<Map<String, dynamic>>()
                .where(
                  (value) =>
                      value['evidence'] == evidence.set &&
                      value['base_collection'] == comparison.index.metadata.collectionId &&
                      value['base_revision'] == comparison.collectionRevision,
                )
                .firstOrNull;
            reviewId = matching?['id'] as String?;
            if (reviewId != null) {
              final priorPosition = matching!['reviewed_position'] as int;
              final opened = await _read(source, selectedId: reviewId);
              final existing = _storedReview(opened, reviewId);
              if (existing == null || opened['generation'] != store['generation']) return null;
              final proof = await _originals(source, after: existing['position'] as int?, through: priorPosition);
              // A new requested review may refresh a stale preview. A review that settled while this
              // request was running keeps one identity for overlapping evidence.
              final refresh = !scheduled && priorPosition < last && _section(previous, 'reviews').containsKey(reviewId);
              if (refresh || !_covers((existing['versions'] as Map).cast<String, String>(), proof)) {
                final decision = await _approvalReceipt((
                  source: source,
                  corpus: corpus!,
                  store: store,
                  record: existing,
                  review: PrivateFindingsReview.fromJson(existing),
                ));
                if (decision == null) {
                  reviews.remove(reviewId);
                  reviewId = null;
                }
              }
            }
            if (reviewId == null) {
              if (!_makeReviewRoom(reviews, last, comparison)) return null;
              reviewId = _uuid.v4();
              createdReview = true;
              reviews[reviewId] = {
                ...PrivateFindingsReview(
                  id: reviewId,
                  sourceSession: sessionId,
                  lifetime: source.state.lifetime,
                  principal: source.principal!,
                  baseRevision: comparison.collectionRevision,
                  baseCollection: comparison.index.metadata.collectionId,
                  reviewedPosition: last,
                  versions: versions,
                  changes: values.changes,
                ).toJson(),
                'evidence': evidence.set,
                if (messages.conversations != null) 'member_digests': evidence.members.toList(),
                'created_at': DateTime.now().toUtc().toIso8601String(),
                'summary_id': id,
                'included_ids': comparison.entries.map((entry) => entry.id).toList(),
                'position': ?rangeStart,
              };
            }
          }
        }
        final summary = SessionSummary(
          id: id,
          audience: source.principal ?? 'Original conversation',
          first: window.fresh.first.position,
          last: last,
          newlyReviewed: window.fresh.length,
          earlier: window.earlier.length,
          earlierPositions: window.earlier.map((exchange) => exchange.position).toList(),
          skippedBefore: originals.completeBefore
              ? originals.exchanges
                    .where(
                      (exchange) =>
                          exchange.position < window.fresh.first.position && !window.earlier.contains(exchange),
                    )
                    .length
              : null,
          skippedAfter: skippedAfter,
          incomplete: window.incomplete || skippedAfter == null,
          findings: values.findings,
          reviewId: reviewId,
        );
        final retained = reviews.values.map((value) => (value as Map)['summary_id']).toSet();
        final disposable = summaries.keys.where((id) => !retained.contains(id)).toList();
        if (disposable.length >= _maxNotes) summaries.remove(disposable.first);
        summaries[id] = {
          'created_at': DateTime.now().toUtc().toIso8601String(),
          'scope': scopeKey,
          if (comparison != null) 'base_collection': comparison.index.metadata.collectionId,
          'versions': versions,
          'summary': summary.toJson(),
          'position': ?rangeStart,
          'publication_draft': ?values.publication,
        };
        if (scheduled) cursors[scopeKey] = last;
        final ok = await sessions.writeConversationArtifact(
          sessionId,
          source.state.lifetime,
          _kind,
          generation: store['generation'] as String?,
          next: {
            ...store,
            'generation': _uuid.v4(),
            'summaries': summaries,
            'reviews': reviews,
            'rejected': rejected,
            'cursors': cursors,
          },
          stillAllowed: liveGrant,
        );
        return ok ? (summary: summary, createdReview: createdReview) : null;
      });
      if (outcome == null) return FindingsOutcome(FindingsStatus.unavailable, extraction: extraction);
      return FindingsOutcome(
        outcome.summary.findings.isEmpty ? FindingsStatus.empty : FindingsStatus.ready,
        summary: outcome.summary,
        extraction: extraction,
        createdReview: outcome.createdReview,
        hasUnreviewedLater: scheduled && skippedAfter != 0,
      );
    } on FileSystemException {
      return unavailable;
    } on FormatException {
      return unavailable;
    } on StateError {
      return unavailable;
    }
  }

  /// Recent senders are route candidates. The current channel owner must authorize them before a scan.
  Future<Iterable<String>> recentSenders(String id, {required bool Function() stillReading}) async {
    const capacity = 12;
    if (messages.conversations case final store?) {
      if (!stillReading()) return const [];
      return store.recentSenders(id, (await sessions.getConversationState(id)).lifetime, capacity);
    }
    final senders = <String>{};
    await for (final message in messages.scanMessages(id, maxBytes: findingsTranscriptScanBytes)) {
      if (!stillReading()) break;
      final sender = originalMetadata(message)?['senderId'];
      if (message.role == 'user' && sender is String) {
        senders.remove(sender);
        senders.add(sender);
        if (senders.length > capacity) senders.remove(senders.first);
      }
    }
    return senders.toList().reversed;
  }

  /// Last scheduled settlement for the admitted audience in the current lifetime.
  Future<int?> scheduledPosition(String id, {TurnProvenance? provenance}) async {
    final source = await _source(id, provenance);
    if (source == null) return null;
    return (_section(await _read(source), 'cursors')[source.scope ?? 'personal'] as int?) ?? 0;
  }

  /// List only locators in the admitted conversation. Opening one rechecks the originals.
  Future<List<({String id, int first, int last})>> channelNotes(String id, TurnProvenance provenance) async {
    final source = await _source(id, provenance);
    if (source == null || source.scope == null) return [];
    final summaries = _section(await _read(source), 'summaries');
    if (!_sameSource(source, await _source(id, provenance))) return [];
    return [
      for (final entry in summaries.entries.toList().reversed)
        if (entry.value
            case {'scope': final scope, 'summary': {'first': int first, 'last': int last, 'findings': [_, ...]}}
            when scope == source.scope)
          (id: entry.key, first: first, last: last),
    ];
  }

  Future<SessionSummary?> openSummary(String id, String summaryId, {TurnProvenance? provenance}) async {
    final pair = await _open(id, summaryId, provenance);
    if (pair == null) return null;
    final (source, record, _) = pair;
    final summary = record['summary'] as Map<String, dynamic>;
    String? visibleReview;
    if (summary['review_id'] case final String reviewId) {
      if (await openReview(source.session.id, reviewId) != null) visibleReview = reviewId;
      if (await _verifiedOriginals(
            source,
            provenance,
            (record['versions'] as Map).cast<String, String>(),
            after: record['position'] as int?,
            through: summary['last'] as int,
          ) ==
          null) {
        return null;
      }
    }
    return SessionSummary.fromJson(summary, reviewId: visibleReview);
  }

  Future<ScopedOriginal?> openSource(
    String id,
    String summaryId,
    String messageId, {
    TurnProvenance? provenance,
  }) async {
    final opened = await _open(id, summaryId, provenance);
    if (opened == null) return null;
    final (_, record, originals) = opened;
    final summary = SessionSummary.fromJson(record['summary'] as Map<String, dynamic>, reviewId: null);
    if (!summary.findings.any((finding) => finding.sources.contains(messageId))) return null;
    return _findOriginal(originals, messageId);
  }

  /// A private review can only be opened within the same private corpus.
  Future<PrivateFindingsReview?> openReview(String id, String reviewId, {String? principal}) async =>
      (await _openReview(id, reviewId, principal: principal))?.review;

  Future<ScopedOriginal?> openReviewSource(String id, String reviewId, String messageId, {String? principal}) async =>
      (await _openReview(id, reviewId, principal: principal, messageId: messageId))?.original;

  Future<({PrivateFindingsReview review, ScopedOriginal? original})?> _openReview(
    String id,
    String reviewId, {
    String? principal,
    String? messageId,
  }) async {
    final selected = await _reviewContext(id, reviewId, principal);
    if (selected == null) return null;
    final review = selected.review;
    if (messageId != null && !review.changes.any((change) => change.sources.contains(messageId))) return null;
    final originals = await _reviewOriginals(selected);
    final latest = await _reviewSource(id);
    if (originals == null ||
        jsonEncode(_storedReview(await _read(selected.source, selectedId: reviewId), reviewId)) !=
            jsonEncode(selected.record) ||
        !_sameReviewDestination(selected, latest)) {
      return null;
    }
    if (messageId == null) return (review: review, original: null);
    final original = _findOriginal(originals, messageId);
    return original == null || original.version != review.versions[messageId]
        ? null
        : (review: review, original: original);
  }

  /// The decision surface can reject a set without keeping its protected values as a tombstone.
  Future<bool> reject(String id, String reviewId, {required String principal}) => mutations.run(id, () async {
    final selected = await _reviewContext(id, reviewId, principal);
    return selected != null && (await _rejectReview(selected)).status == MemoryReviewStatus.rejected;
  });

  Future<(_Source, Map<String, dynamic>, ScopedOriginals)?> _open(
    String id,
    String summaryId,
    TurnProvenance? provenance,
  ) async {
    final source = await _source(id, provenance);
    if (source == null) return null;
    final record =
        _section(await _read(source, selectedId: summaryId), 'summaries')[summaryId] as Map<String, dynamic>?;
    if (record == null || record['scope'] != (source.scope ?? 'personal')) return null;
    if (messages.conversations != null && source.principal != null) {
      final collection = record['base_collection'];
      if (collection is! String || corpusFor(source.session)?.matchesReviewCollection(collection) != true) return null;
    }
    final originals = await _originals(
      source,
      after: record['position'] as int?,
      through: (record['summary'] as Map<String, dynamic>)['last'] as int,
    );
    if (!_covers((record['versions'] as Map).cast<String, String>(), originals) ||
        !_sameSource(source, await _source(id, provenance))) {
      return null;
    }
    return (source, record, originals);
  }

  /// A memory proposal outlives archiving, so its review opens an archived source. Nothing else does.
  Future<_Source?> _reviewSource(String id) => _source(id, null, archived: true);

  static bool _isArchived(_Source source) => source.session.type == SessionType.archive;

  Future<_Source?> _source(String id, TurnProvenance? provenance, {bool archived = false}) async {
    final session = await sessions.getSession(id);
    if (session == null || !session.hasSearchableOrigin || session.type == SessionType.archive && !archived) {
      return null;
    }
    final state = await sessions.getConversationState(id);
    if (state.clearing) return null;
    final audience = ConversationMemoryAudience.resolve(session, provenance);
    if (audience == ConversationMemoryAudience.channel) {
      if (provenance == null || provenance.delegated || provenance.sessionKey != session.channelKey) return null;
      final scope = channelScope?.call(session, provenance);
      return scope == null ? null : (session: session, state: state, scope: scope, principal: null);
    }
    if (!audience.canWritePrivateCorpus) return null;
    return (session: session, state: state, scope: null, principal: SessionService.persistedPrincipal(session));
  }

  Future<ScopedOriginals?> _verifiedOriginals(
    _Source source,
    TurnProvenance? provenance,
    Map<String, String> versions, {
    bool context = false,
    int? after,
    int? through,
    bool Function()? stillReading,
  }) async {
    final archived = _isArchived(source);
    final current = await _source(source.session.id, provenance, archived: archived);
    if (current == null || !_sameSource(source, current, context: context)) return null;
    final originals = await _originals(current, after: after, through: through, stillReading: stillReading);
    return _covers(versions, originals) &&
            _sameSource(source, await _source(source.session.id, provenance, archived: archived), context: context)
        ? originals
        : null;
  }

  static bool _sameSource(_Source source, _Source? current, {bool context = false}) =>
      current != null &&
      source.state.lifetime == current.state.lifetime &&
      source.scope == current.scope &&
      source.principal == current.principal &&
      source.session.workspace == current.session.workspace &&
      (!context ||
          (jsonEncode((source.state.nextContext ?? source.state.currentContext)?.toJson()) ==
                  jsonEncode((current.state.nextContext ?? current.state.currentContext)?.toJson()) &&
              source.session.provider == current.session.provider &&
              source.session.executionMode == current.session.executionMode &&
              source.session.securityProfile == current.session.securityProfile));

  Future<ScopedOriginals> _originals(
    _Source source, {
    int? after,
    int? through,
    bool recent = false,
    bool Function()? stillReading,
  }) => after == null
      ? readScopedOriginals(messages, source.session.id, source.state, source.scope)
      : readScopedCompletionRange(
          messages,
          source.session.id,
          source.state,
          source.scope,
          after: after,
          through: through,
          recent: recent,
          stillReading: stillReading,
        );

  Future<Map<String, dynamic>> _read(_Source source, {String? selectedId}) async {
    final id = source.session.id;
    final lifetime = source.state.lifetime;
    if (messages.conversations case final store?) {
      return await store.artifact<Map<String, dynamic>>(
            id,
            lifetime,
            _kind.name,
            (data) async => data[_kind.name] as Map<String, dynamic>,
            selectedId: selectedId,
            archived: _isArchived(source),
          ) ??
          {};
    }
    return await sessions.readConversationArtifact(id, lifetime, _kind) ?? {};
  }

  static Map<String, dynamic> _section(Map<String, dynamic> store, String name) =>
      Map.of(store[name] as Map<String, dynamic>? ?? const {});

  static bool _covers(Map<String, String> versions, ScopedOriginals originals) {
    final checked = <String, String>{
      for (final original in originals.exchanges.expand((exchange) => exchange.originals))
        if (versions.containsKey(original.id)) original.id: original.version,
    };
    return versions.entries.every((entry) => checked[entry.key] == entry.value);
  }

  static ScopedOriginal? _findOriginal(ScopedOriginals originals, String id) =>
      originals.exchanges.expand((exchange) => exchange.originals).where((row) => row.id == id).firstOrNull;

  static _Window _bound(
    ScopedOriginals originals,
    List<ScopedExchange> eligible,
    List<Map<String, String>> comparison, {
    required bool recent,
    required bool publicationReview,
  }) {
    final candidates = recent ? eligible.reversed : eligible;
    final fresh = <ScopedExchange>[];
    final earlier = <ScopedExchange>[];
    bool fits(List<ScopedExchange> next, List<ScopedExchange> reread) =>
        utf8.encode(_input(next, reread, comparison, publicationReview)).length <= _maxInput;
    for (final exchange in candidates.take(findingsNewExchangeLimit)) {
      if (!fits([...fresh, exchange], earlier)) break;
      fresh.add(exchange);
    }
    if (recent) fresh.sort((a, b) => a.position.compareTo(b.position));
    if (fresh.isNotEmpty) {
      final older = originals.exchanges.reversed.where((exchange) => exchange.position < fresh.first.position);
      for (final exchange in older.take(findingsEarlierExchangeLimit)) {
        if (!fits(fresh, [...earlier, exchange])) break;
        earlier.add(exchange);
      }
    }
    return (
      fresh: fresh,
      earlier: earlier.reversed.toList(),
      incomplete:
          !originals.completeBefore ||
          fresh.length < eligible.length ||
          fresh.isNotEmpty && fresh.first.position > 1 ||
          [...fresh, ...earlier].expand((exchange) => exchange.originals).any((row) => excerptOffset(row) > 0),
    );
  }

  static int excerptOffset(ScopedOriginal original) => max(0, original.text.length - ScopedOriginal.maxExcerptChars);

  static String _input(
    List<ScopedExchange> fresh,
    List<ScopedExchange> earlier,
    List<Map<String, String>>? comparison,
    bool publicationReview,
  ) {
    List<Map<String, Object?>> encode(List<ScopedExchange> exchanges) => [
      for (final row in exchanges.expand((exchange) => exchange.originals))
        {
          'message_id': row.id,
          'position': row.position,
          'speaker_id': row.senderId,
          'speaker_name': row.senderDisplayName,
          'role': row.parent.role,
          'text': row.excerpt(excerptOffset(row))['text'],
        },
    ];
    return jsonEncode({
      'earlier_originals': encode(earlier),
      'new_originals': encode(fresh),
      'private_base': comparison,
      if (publicationReview) 'publication_review': true,
    });
  }

  static _Validated? _validate(
    Map<String, dynamic> payload,
    Map<String, String> versions,
    MemoryCurationSnapshot? comparison,
  ) {
    if (utf8.encode(jsonEncode(payload)).length > _maxOutput ||
        const SchemaValidator().validate(payload, sessionFindingsSchema).isNotEmpty) {
      return null;
    }
    List<String>? sources(Map<String, dynamic> row) {
      final ids = (row['sources'] as List).cast<String>();
      if (ids.isEmpty || ids.toSet().length != ids.length || !ids.every(versions.containsKey)) return null;
      return ids;
    }

    final findings = <SessionFinding>[];
    for (final row in (payload['findings'] as List).cast<Map<String, dynamic>>()) {
      final ids = sources(row);
      final text = row['text'] as String;
      if (ids == null || text.trim().isEmpty) return null;
      findings.add((kind: row['kind'] as String, text: text, sources: ids));
    }
    final changes = <FindingsChange>[];
    final revised = <String>{};
    for (final row in (payload['changes'] as List).cast<Map<String, dynamic>>()) {
      final ids = sources(row);
      final entryId = row['entry_id'] as String?;
      final topic = row['topic'] as String;
      final existing = comparison?.entries.where((entry) => entry.id == entryId).firstOrNull;
      if (comparison == null ||
          ids == null ||
          entryId != null && (existing?.topic != topic || !revised.add(entryId)) ||
          ['summary', 'after', 'reason'].any((key) => (row[key] as String).trim().isEmpty)) {
        return null;
      }
      try {
        validateMemoryTopic(topic);
      } on FormatException {
        return null;
      } on ArgumentError {
        return null;
      }
      changes.add((
        entryId: entryId,
        entryRevision: existing?.revision,
        topic: topic,
        before: existing?.content,
        summary: row['summary'] as String,
        after: row['after'] as String,
        reason: row['reason'] as String,
        sources: ids,
      ));
    }
    final publication = payload['publication'] as Map<String, dynamic>?;
    if (publication != null) {
      final ids = sources(publication);
      if (ids == null || _supportingPublicationSource(findings, ids) == null) return null;
    }
    return (findings: findings, changes: changes, publication: publication);
  }
}
