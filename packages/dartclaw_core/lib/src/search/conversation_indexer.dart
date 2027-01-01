import 'dart:async';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';

import '../storage/message_service.dart';
import '../storage/session_service.dart';
import 'conversation_index_projection.dart';

/// Projects message and session mutations into the derived conversation index.
final class ConversationIndexer implements MessageServiceObserver, SessionServiceObserver {
  static final _log = Logger('ConversationIndexer');

  /// Creates an indexer over the authoritative session and message stores.
  new({
    required this.index,
    required this.sessions,
    required this.messages,
    this.synchronizeVectors,
    this.userId = 'owner',
  });

  /// Derived conversation index.
  final FullTextIndex index;

  /// Session metadata authority.
  final SessionService sessions;

  /// Message NDJSON authority.
  final MessageService messages;

  /// Reconciles vectors after a lexical mutation, with provider-independent removal for retirement.
  final Future<void> Function(Iterable<String> documentIds, {required String userId, required bool retiring})?
  synchronizeVectors;

  /// Fallback scope for sessions without pinned workspace ownership.
  final String userId;

  Future<void> _pending = Future.value();

  /// Completes after every queued index mutation has settled.
  Future<void> get idle => _pending;

  @override
  void onMessageAppended(Message message) {
    _enqueue(() async {
      final session = await sessions.getSession(message.sessionId);
      if (session == null || !session.hasSearchableOrigin) return;
      final state = await sessions.getDispatchState(session.id, messageId: message.id);
      if (!state.includesMessage(message.id)) return;
      if (state.clearedAt case final cleared? when message.createdAt.isBefore(cleared)) {
        if (await messages.getMessage(session.id, message.id) == null) return;
      }
      final principal = _principal(session);
      final document = ConversationIndexProjection.document(
        message: message,
        originType: session.originType,
        retention: session.retention,
        lifetime: state.lifetime,
      );
      if (document == null) return;
      // Installed originals already committed the lexical mutation with the message.
      if (messages.conversations == null) await index.upsert([document], userId: principal);
      await synchronizeVectors?.call([document.id], userId: principal, retiring: false);
    });
  }

  @override
  void onMessagesCleared(String sessionId, List<String> messageIds) {
    _enqueue(() async {
      final session = await sessions.getSession(sessionId);
      if (session == null) return;
      await _deleteSession(sessionId, session);
    });
  }

  @override
  void onSessionDeleting(String sessionId, Session? session) {
    _enqueue(() => _deleteSession(sessionId, session));
  }

  @override
  void onSessionTypeChanged(String sessionId, SessionType oldType, SessionType newType) {
    if (oldType.isChatFacing == newType.isChatFacing) return;
    if (!newType.isChatFacing) {
      _enqueue(() async => _deleteSession(sessionId, await sessions.getSession(sessionId)));
      return;
    }
    _enqueue(() async {
      final session = await sessions.getSession(sessionId);
      if (session == null || !session.hasSearchableOrigin) return;
      final principal = _principal(session);
      final stored = await messages.getMessages(sessionId);
      final state = await sessions.getConversationState(sessionId);
      final documents = stored
          .where((message) => state.includesMessage(message.id))
          .map(
            (message) => ConversationIndexProjection.document(
              message: message,
              originType: session.originType,
              retention: session.retention,
              lifetime: state.lifetime,
            ),
          )
          .whereType<SearchDocument>()
          .toList(growable: false);
      if (documents.isEmpty) return;
      await index.upsert(documents, userId: principal);
      await synchronizeVectors?.call(documents.map((document) => document.id), userId: principal, retiring: false);
    });
  }

  Future<void> _deleteSession(String sessionId, Session? session) async {
    // Installed retirement is scoped and atomic, including vector retirement.
    if (messages.conversations != null) return;
    final principal = session == null ? userId : _principal(session);
    final ids = await ConversationIndexProjection.retireSessions(index, userId: principal, sessionIds: {sessionId});
    await synchronizeVectors?.call(ids, userId: principal, retiring: true);
  }

  void _enqueue(Future<void> Function() mutation) {
    _pending = _pending.then((_) async {
      try {
        await mutation();
      } catch (error, stackTrace) {
        _log.warning('Conversation indexing failed: $error', error, stackTrace);
      }
    });
  }

  String _principal(Session session) => SessionService.persistedPrincipal(session, fallbackUserId: userId);
}
