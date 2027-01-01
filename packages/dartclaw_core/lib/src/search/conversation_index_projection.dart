import 'package:collection/collection.dart' show MapEquality;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import '../storage/message_service.dart';
import '../storage/session_service.dart';
import 'postgres_fts_index.dart';

/// Counts produced while projecting the authoritative conversation corpus.
final class ConversationProjectionResult({
  required final int messageCount,

  /// Chat-facing sessions containing indexed messages.
  required final int sessionCount,
  required Iterable<String> principals,
}) {
  /// Principals reconciled from configured and persisted session ownership.
  final Set<String> principals = Set.unmodifiable(principals);
}

/// Projects eligible originals from the conversation store.
final class ConversationIndexProjection({
  required final SessionService sessions,
  required final MessageService messages,

  /// Fallback scope for sessions without pinned workspace ownership.
  final String userId = 'owner',

  /// Principals whose stale rows must be cleared during a complete rebuild.
  final Set<String> configuredPrincipals = const {'owner'},
}) {
  Map<(String principal, String scope), int>? _projectedCounts;

  /// Identifies a conversation lifetime within one principal's derived corpus.
  static String scopeId(String sessionId, int lifetime) => '$sessionId/$lifetime';

  /// Identifies one source copy within a conversation lifetime.
  static String documentId(String sessionId, String messageId, {int lifetime = 0}) =>
      '${scopeId(sessionId, lifetime)}/$messageId';

  /// Scopes raw search and diagnostics to conversations that can still be opened.
  Future<Map<String, int>> searchableLifetimes(Set<String> principals) async {
    final current = <String, int>{};
    for (final session in await sessions.listSessions()) {
      if (!session.hasSearchableOrigin || !principals.contains(_principal(session))) continue;
      final state = await sessions.getConversationState(session.id);
      if (!state.clearing) current[session.id] = state.lifetime;
    }
    return current;
  }

  /// Rechecks the canonical originals at disclosure. An admitted lookup is scoped
  /// to one conversation and must not rescan the entire file for each tail hit.
  Future<bool> areCurrentResults(
    Iterable<({String principal, SearchResult result})> hits, {
    required bool scopedLookup,
  }) async {
    Map<String, Message>? window;
    for (final (:principal, :result) in hits) {
      final sessionId = sessionIdOf(result);
      final session = await sessions.getSession(sessionId);
      if (session == null || !session.hasSearchableOrigin || _principal(session) != principal) return false;
      final state = await sessions.getConversationState(session.id);
      final messageId = messageIdOf(result);
      if (!state.includesMessage(messageId) ||
          result.id != documentId(session.id, messageId, lifetime: state.lifetime)) {
        return false;
      }
      if (scopedLookup && window == null) {
        final originals = await messages.getLookupOriginals(session.id);
        window = {for (final row in originals.head.followedBy(originals.tail)) row.id: row};
      }
      final message = window == null ? await messages.getMessage(session.id, messageId) : window[messageId];
      if (message == null ||
          message.sessionId != session.id ||
          message.role != result.metadata['role'] ||
          message.content != result.chunk ||
          message.createdAt.toUtc() != result.timestamp.toUtc() ||
          (await sessions.getConversationState(session.id)).revision != state.revision) {
        return false;
      }
    }
    return true;
  }

  /// Maps index metadata back to the canonical session identity.
  static String sessionIdOf(SearchResult result) => result.metadata['session_id']!.split('/').first;

  /// Maps a derived key back to the canonical message identity.
  static String messageIdOf(SearchResult result) => result.id.split('/').last;

  /// Maps one eligible persisted message to its index document.
  static SearchDocument? document({
    required Message message,
    required SessionType originType,
    ConversationRetention retention = ConversationRetention.durable,
    int lifetime = 0,
  }) {
    if (!retention.isDurable ||
        !originType.isChatFacing ||
        originType == SessionType.archive ||
        (message.role != 'user' && message.role != 'assistant')) {
      return null;
    }
    return SearchDocument(
      id: documentId(message.sessionId, message.id, lifetime: lifetime),
      chunks: [message.content],
      metadata: {'session_id': scopeId(message.sessionId, lifetime), 'role': message.role},
      timestamp: message.createdAt.toUtc(),
    );
  }

  /// Streams one bounded document batch per chat-facing session.
  Stream<({String principal, List<SearchDocument> documents})> documents() async* {
    final chatTypes = SessionType.values.where((type) => type.isChatFacing).toList(growable: false);
    final selected = await sessions.listSessions(types: chatTypes);
    for (final session in selected.where((session) => session.hasSearchableOrigin)) {
      final state = await sessions.getConversationState(session.id);
      final batch = (await messages.getMessages(session.id))
          .where((message) => state.includesMessage(message.id))
          .map(
            (message) => document(
              message: message,
              originType: session.originType,
              retention: session.retention,
              lifetime: state.lifetime,
            ),
          )
          .whereType<SearchDocument>()
          .toList(growable: false);
      yield (principal: _principal(session), documents: batch);
    }
  }

  /// Replaces every known principal corpus and populates them from session messages.
  Future<ConversationProjectionResult> populate(FullTextIndex index) async {
    final principals = await _principals();
    for (final principal in principals) {
      await index.replaceAll(const [], userId: principal);
    }
    final counts = <(String principal, String scope), int>{};
    await for (final batch in documents()) {
      if (batch.documents.isEmpty) continue;
      await index.upsert(batch.documents, userId: batch.principal);
      counts[(batch.principal, batch.documents.first.metadata['session_id']!)] = batch.documents.length;
    }
    _projectedCounts = Map.unmodifiable(counts);
    return ConversationProjectionResult(
      messageCount: counts.values.fold(0, (total, count) => total + count),
      sessionCount: counts.length,
      principals: principals,
    );
  }

  /// Removes stale scopes after a prior clear or deletion lost its index update.
  Future<void> reconcileRetired(FullTextIndex index) async {
    final principals = await _principals();
    final live = await searchableLifetimes(principals);
    final scopes = {for (final entry in live.entries) scopeId(entry.key, entry.value)};
    for (final principal in principals) {
      await _retire(index, userId: principal, retire: (row) => !scopes.contains(row.metadata['session_id']));
    }
  }

  /// Retires the indexed copies belonging to the deleted or cleared sessions.
  static Future<Set<String>> retireSessions(
    FullTextIndex index, {
    required String userId,
    required Set<String> sessionIds,
  }) => _retire(index, userId: userId, retire: (row) => sessionIds.contains(sessionIdOf(row)));

  static Future<Set<String>> _retire(
    FullTextIndex index, {
    required String userId,
    required bool Function(SearchResult row) retire,
  }) async {
    final count = await index.count(userId: userId);
    if (count == 0) return const {};
    final rows = await index.listRecent(userId: userId, limit: count);
    final ids = rows.where(retire).map((row) => row.id).toSet();
    if (ids.isNotEmpty) await index.delete(ids, userId: userId);
    return ids;
  }

  Future<Set<String>> _principals() async => {
    ...configuredPrincipals,
    userId,
    for (final session in await sessions.listSessions(types: SessionType.values)) _principal(session),
  };

  /// Confirms the authoritative source still matches the latest population.
  Future<bool> authenticateComplete() async {
    final projected = _projectedCounts;
    if (projected == null) return false;
    return const MapEquality<(String, String), int>().equals(projected, await _sourceCounts());
  }

  /// Publishes an installed projection atomically under its original's writer.
  Future<ConversationProjectionResult> rebuild(FullTextIndex index) {
    final originals = messages.conversations;
    if (originals == null) return populate(index);
    return originals.backend.transaction(
      (tx) => populate(
        PostgresFtsIndex.withinTransaction(
          tx,
          table: PostgresFtsTable.conversationChunks,
          language: originals.language,
        ),
      ),
    );
  }

  Future<Map<(String principal, String scope), int>> _sourceCounts() async {
    final counts = <(String principal, String scope), int>{};
    await for (final batch in documents()) {
      if (batch.documents.isNotEmpty) {
        counts[(batch.principal, batch.documents.first.metadata['session_id']!)] = batch.documents.length;
      }
    }
    return counts;
  }

  String _principal(Session session) => SessionService.persistedPrincipal(session, fallbackUserId: userId);
}
