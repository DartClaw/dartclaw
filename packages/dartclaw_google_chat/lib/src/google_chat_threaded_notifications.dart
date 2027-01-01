import 'package:dartclaw_core/dartclaw_core.dart' show ChannelClaims;
import 'package:dartclaw_core/dartclaw_core.dart'
    show
        ChannelNotification,
        ChannelNotificationKind,
        ChannelResponse,
        ThreadedNotifications,
        ThreadedPost,
        threadIdMetadataKey;
import 'package:logging/logging.dart';

import 'chat_card_builder.dart';
import 'google_chat_rest_client.dart' show GoogleChatRestClient, isThreadInSpace;
import 'google_chat_utils.dart';

/// Google Chat's [ThreadedNotifications]: threads are named by the server
/// (`spaces/X/threads/Y`), and notifications render as Cards v2.
class GoogleChatThreadedNotifications implements ThreadedNotifications {
  static final _log = Logger('GoogleChatThreadedNotifications');

  final GoogleChatRestClient _restClient;
  final void Function(String spaceName, String threadName) _noteParticipation;
  final ChatCardBuilder _cards;

  /// Creates the capability over [restClient] and [cards]; every post it makes is reported to
  /// [noteParticipation], so a reply in that thread needs no mention.
  const new(
    this._restClient, {
    required void Function(String spaceName, String threadName) noteParticipation,
    ChatCardBuilder cards = const ChatCardBuilder(),
  }) : _noteParticipation = noteParticipation,
       _cards = cards;

  @override
  String? extractThread(Map<String, dynamic> metadata) {
    final threadName = metadata[threadIdMetadataKey];
    final space = metadata['spaceName'];
    return threadName is String && space is String && isThreadInSpace(threadName, space) ? threadName : null;
  }

  @override
  ChannelResponse render(ChannelNotification notification) {
    try {
      final card = switch (notification.kind) {
        ChannelNotificationKind.task => _cards.taskNotification(
          taskId: notification.id,
          title: notification.title,
          status: notification.status,
          description: notification.body,
          errorSummary: notification.error,
          requestedBy: notification.requestedBy,
          createdAt: notification.createdAt,
          updatedAt: notification.updatedAt,
          includeReviewButtons: notification.reviewActions,
        ),
        ChannelNotificationKind.run => _cards.runNotification(
          runId: notification.id,
          title: notification.title,
          status: notification.status,
          facts: notification.facts,
          body: notification.body,
          errorSummary: notification.error,
          actions: notification.actions,
          actionData: notification.actionData,
        ),
      };
      return ChannelResponse(text: notification.text, structuredPayload: card);
    } catch (error, stackTrace) {
      _log.warning(
        'Failed to build Google Chat card for ${notification.kind.name} ${notification.id}',
        error,
        stackTrace,
      );
      return ChannelResponse(text: notification.text);
    }
  }

  @override
  Future<ThreadedPost?> sendToNewThread(String recipientId, ChannelResponse response, {required String threadKey}) =>
      _send(recipientId, response, threadKey: threadKey);

  @override
  Future<ThreadedPost?> sendToThread(String recipientId, ChannelResponse response, {required String threadId}) =>
      _send(recipientId, response, threadName: threadId);

  @override
  Future<bool> edit(String recipientId, String messageId, ChannelResponse response) async {
    final card = response.structuredPayload;
    if (card == null) {
      // A text-only patch would leave the original card, and its buttons, in place.
      _log.warning('Google Chat edit of $messageId refused: the response carries no card');
      return false;
    }
    if (!messageId.startsWith('$recipientId/messages/')) return false;
    return _restClient.editCardMessage(
      messageId,
      card,
      outboundFallbackText(response),
      canDeliver: () => response.mayDeliver,
    );
  }

  /// Sends the card, then the plain text when the card is refused.
  Future<ThreadedPost?> _send(
    String recipientId,
    ChannelResponse response, {
    String? threadKey,
    String? threadName,
  }) async {
    final card = response.structuredPayload;
    if (card != null) {
      final sent = await _restClient.send(
        spaceName: recipientId,
        card: card,
        threadKey: threadKey,
        threadName: threadName,
        canDeliver: () => response.mayDeliver,
      );
      if (sent.messageName != null) {
        return _post(recipientId, sent);
      }
      if (ChannelClaims.tracking) return null;
      _log.warning('Google Chat threaded card send failed for $recipientId, falling back to plain text');
    }

    final text = outboundFallbackText(response);
    if (text.isEmpty) {
      return null;
    }
    return _post(
      recipientId,
      await _restClient.send(
        spaceName: recipientId,
        text: text,
        threadKey: threadKey,
        threadName: threadName,
        canDeliver: () => response.mayDeliver,
      ),
    );
  }

  ThreadedPost? _post(String recipientId, ({String? messageName, String? threadName}) sent) {
    final messageName = sent.messageName;
    final threadName = sent.threadName;
    if (messageName == null || threadName == null) {
      return null;
    }
    _noteParticipation(recipientId, threadName);
    return ThreadedPost(threadId: threadName, messageId: messageName);
  }
}
