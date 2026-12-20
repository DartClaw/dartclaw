import 'package:collection/collection.dart' show MapEquality;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';

import 'conversation_index_projection.dart';

/// Searches one owner's conversation corpus.
typedef ConversationSearchQuery = Future<List<SearchResult>> Function(
  String query, {
  required String userId,
  required int limit,
  FullTextSearchScope? scope,
  SearchDiagnosticsSink? diagnostics,
});

/// Result of one conversation search request.
final class ConversationSearchOutcome {
  /// Creates a successful search outcome.
  const new success({required this.hits, required this.total}) : failure = null;

  /// Creates a failed search outcome without presenting it as an empty match.
  const new failed(this.failure) : hits = const [], total = 0;

  /// Ranked hits after scope filtering and pagination.
  final List<ConversationHit> hits;

  /// Scoped match count before pagination. Hybrid totals use a fixed semantic candidate budget.
  final int total;

  /// Stable failure code, or `null` on success.
  final String? failure;

  /// Whether the index query completed successfully.
  bool get succeeded => failure == null;
}

/// One scored conversation-message search hit with persisted provenance.
final class const ConversationHit({
  required final String messageId,

  /// Derived identity for correlating the result with rank evidence.
  required final String documentId,

  /// Zero-based index of the chunk within the document.
  final int chunkIndex = 0,
  required final String sessionId,
  required final String role,

  /// Timestamp of the original message in UTC.
  required final DateTime createdAt,
  required final String text,

  /// Backend-native relevance score.
  required final double score,
});

/// Searches the instance owner's derived conversation corpus.
final class ConversationSearchService {
  static final _log = Logger('ConversationSearchService');
  static const _semanticResultBudget = 100;

  /// Creates a service over one conversation index instance.
  const new({required this.index, this.query, this.userId = 'owner', this.userIds, this.projection});

  /// Derived conversation index.
  final FullTextIndex index;

  /// The source authority for production reads.
  final ConversationIndexProjection? projection;

  /// Optional query implementation used instead of the lexical index.
  final ConversationSearchQuery? query;

  /// Fallback scope when this search surface covers one principal.
  final String userId;

  /// Principal scopes included in this administrative search surface.
  final Set<String>? userIds;

  /// Returns best-first matching persisted messages for [userId].
  ///
  /// This principal-local entry point deliberately ignores [userIds]. Product
  /// owner aggregation goes through [searchAdministrative].
  Future<List<ConversationHit>> search(String query, {int limit = 20, SearchDiagnosticsSink? diagnostics}) async {
    final outcome = await _search(query, principals: {userId}, limit: limit, diagnostics: diagnostics);
    return outcome.hits;
  }

  /// Searches the configured administrative principal set.
  ///
  /// [principals] can only narrow the configured set. Session filtering happens
  /// before [limit], so excluded conversations cannot affect [total] or pages.
  Future<ConversationSearchOutcome> searchAdministrative(
    String query, {
    Set<String>? principals,
    Map<String, int>? conversationLifetimes,
    int? limit = 20,
    SearchDiagnosticsSink? diagnostics,
  }) {
    final configured = userIds ?? {userId};
    final selected = principals == null ? configured : configured.intersection(principals);
    return _search(
      query,
      principals: selected,
      conversationLifetimes: conversationLifetimes,
      limit: limit,
      semanticResultBudget: _semanticResultBudget,
      diagnostics: diagnostics,
    );
  }

  /// Searches the exact documents admitted by the conversation's source authority.
  Future<ConversationSearchOutcome> searchOriginals(
    String query, {
    required String principal,
    required Set<String> documentIds,
    required int limit,
  }) => _search(query, principals: {principal}, sourceScope: FullTextSearchScope.documents(documentIds), limit: limit);

  Future<ConversationSearchOutcome> _search(
    String naturalLanguageQuery, {
    required Set<String> principals,
    Map<String, int>? conversationLifetimes,
    FullTextSearchScope? sourceScope,
    int? semanticResultBudget,
    required int? limit,
    SearchDiagnosticsSink? diagnostics,
  }) async {
    if (limit != null && limit < 1) throw ArgumentError.value(limit, 'limit', 'must be positive');
    if (conversationLifetimes?.isEmpty ?? false) return const ConversationSearchOutcome.success(hits: [], total: 0);
    try {
      final scopedIndex = index as ScopedFullTextIndex;
      final source = projection;
      final derivedLifetimes = conversationLifetimes == null && sourceScope == null
          ? await source?.searchableLifetimes(principals)
          : null;
      final lifetimes = conversationLifetimes ?? derivedLifetimes;
      final scope =
          sourceScope ??
          (lifetimes == null
              ? null
              : FullTextSearchScope(
                  metadataKey: 'session_id',
                  acceptedValues: lifetimes.entries.map(
                    (entry) => ConversationIndexProjection.scopeId(entry.key, entry.value),
                  ),
                ));
      if (scope?.acceptedValues.isEmpty == true) {
        if (query != null) diagnostics?.call(SearchDiagnostics(candidates: const [], unembeddedCount: 0));
        return const ConversationSearchOutcome.success(hits: [], total: 0);
      }
      final buffered = <SearchDiagnostics>[];
      final ranked = <_PrincipalResult>[];
      var total = 0;
      final orderedPrincipals = principals.toList(growable: false)..sort();
      for (final principal in orderedPrincipals) {
        final injectedQuery = query;
        final principalTotal = injectedQuery == null || semanticResultBudget != null
            ? await scopedIndex.countMatches(naturalLanguageQuery, userId: principal, scope: scope)
            : 0;
        if (injectedQuery == null && principalTotal == 0) continue;
        final candidateLimit = injectedQuery != null && semanticResultBudget != null
            ? principalTotal + semanticResultBudget
            : limit ?? principalTotal;
        final results =
            await (injectedQuery?.call(
                  naturalLanguageQuery,
                  userId: principal,
                  limit: candidateLimit,
                  scope: scope,
                  diagnostics: diagnostics == null ? null : buffered.add,
                ) ??
                (scope == null
                    ? index.search(naturalLanguageQuery, userId: principal, limit: candidateLimit)
                    : scopedIndex.searchScoped(
                        naturalLanguageQuery,
                        userId: principal,
                        scope: scope,
                        limit: candidateLimit,
                      )));
        total += injectedQuery == null ? principalTotal : results.length;
        ranked.addAll([
          for (final (rank, result) in results.indexed)
            _PrincipalResult(principal: principal, rank: rank, result: result),
        ]);
      }
      if (orderedPrincipals.length > 1) ranked.sort(_comparePrincipalResults);
      final page = limit == null ? ranked : ranked.take(limit).toList(growable: false);
      if (source != null) {
        final hits = page.map((candidate) => (principal: candidate.principal, result: candidate.result));
        if (!await source.areCurrentResults(hits, scopedLookup: sourceScope != null)) {
          return const ConversationSearchOutcome.failed('SEARCH_RESULTS_CHANGED');
        }
        if (derivedLifetimes != null &&
            !const MapEquality<String, int>().equals(derivedLifetimes, await source.searchableLifetimes(principals))) {
          return const ConversationSearchOutcome.failed('SEARCH_RESULTS_CHANGED');
        }
      }
      final mapped = page.map((ranked) {
        final result = ranked.result;
        return ConversationHit(
          documentId: result.id,
          messageId: ConversationIndexProjection.messageIdOf(result),
          chunkIndex: result.chunkIndex,
          sessionId: ConversationIndexProjection.sessionIdOf(result),
          role: result.metadata['role']!,
          createdAt: result.timestamp.toUtc(),
          text: result.chunk,
          score: result.score,
        );
      });
      final hits = mapped.toList(growable: false);
      final returned = {for (final hit in hits) (hit.documentId, hit.chunkIndex)};
      for (final evidence in buffered) {
        diagnostics?.call(
          SearchDiagnostics(
            candidates: evidence.candidates.where(
              (candidate) => returned.contains((candidate.documentId, candidate.chunkIndex)),
            ),
            unembeddedCount: evidence.unembeddedCount,
            degradations: evidence.degradations,
          ),
        );
      }
      return ConversationSearchOutcome.success(hits: hits, total: total);
    } catch (error, stackTrace) {
      _log.warning('Conversation search failed: $error', error, stackTrace);
      return const ConversationSearchOutcome.failed('SEARCH_BACKEND_UNAVAILABLE');
    }
  }
}

final class const _PrincipalResult({
  required final String principal,
  required final int rank,
  required final SearchResult result,
});

int _comparePrincipalResults(_PrincipalResult left, _PrincipalResult right) {
  final byNormalizedRank = left.rank.compareTo(right.rank);
  if (byNormalizedRank != 0) return byNormalizedRank;
  final byTimestamp = right.result.timestamp.compareTo(left.result.timestamp);
  if (byTimestamp != 0) return byTimestamp;
  final byPrincipal = left.principal.compareTo(right.principal);
  if (byPrincipal != 0) return byPrincipal;
  final byDocument = left.result.id.compareTo(right.result.id);
  return byDocument != 0 ? byDocument : left.result.chunkIndex.compareTo(right.result.chunkIndex);
}
