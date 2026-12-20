import 'dart:convert';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart'
    show
        Channel,
        ChannelManager,
        ChannelAttachment,
        ChannelMessage,
        ChannelResponse,
        DmAccessController,
        MentionGating,
        ThreadedNotifications,
        chunkNativeChatMarkup,
        resolveRecipientId,
        sourceMessageIdMetadataKey,
        threadIdMetadataKey;
import 'package:logging/logging.dart';

import 'chat_card_builder.dart';
import 'google_chat_config.dart';
import 'google_chat_rest_client.dart' show GoogleChatRestClient, messageNamePattern, typingIndicatorEmoji;
import 'google_chat_threaded_notifications.dart';
import 'google_chat_utils.dart' show asMap, attachmentMetadataKey, outboundFallbackText;
import 'markdown_converter.dart';

const _firstChunkMetadataKey = 'isFirstChunk';

/// Channel adapter that delivers DartClaw responses to Google Chat spaces.
class GoogleChatChannel extends Channel {
  static final _log = Logger('GoogleChatChannel');

  @override
  final String name = 'googlechat';

  @override
  final ChannelType type = ChannelType.googlechat;

  /// Parsed Google Chat runtime configuration.
  final GoogleChatConfig config;

  /// Authenticated REST client used for outbound Google Chat API calls.
  final GoogleChatRestClient restClient;

  /// Optional DM access controller for one-to-one spaces.
  final DmAccessController? dmAccess;

  /// Optional mention-gating helper for group spaces.
  final MentionGating? mentionGating;
  final ChannelManager? _channelManager;
  final Map<String, String> _pendingPlaceholders = {};
  final Map<String, String> _pendingReactions = {};

  /// Creates a Google Chat channel adapter.
  new({
    required this.config,
    required this.restClient,
    ChannelManager? channelManager,
    this.dmAccess,
    this.mentionGating,
  }) : _channelManager = channelManager;

  late final _threadedNotifications = GoogleChatThreadedNotifications(restClient);

  @override
  ThreadedNotifications? get threadedNotifications => _threadedNotifications;

  /// Channel manager used to route normalized inbound messages, if attached.
  ChannelManager? get channelManager => _channelManager;

  @override
  Future<void> connect() async {
    _log.info('Starting Google Chat channel');
    await restClient.testConnection();
    _log.info('Google Chat API credentials verified');
    _log.info('Google Chat channel connected');
  }

  /// Replies privately to the sender of an authenticated inbound message.
  Future<void> replyPrivately(ChannelMessage message, String text, {bool Function()? canDeliver}) async {
    final threadName = message.threadId;
    if (threadName == null) return;
    await restClient.send(
      spaceName: resolveRecipientId(message),
      threadName: threadName,
      text: const HtmlEscape(HtmlEscapeMode.element).convert(text),
      privateViewer: message.senderJid,
      canDeliver: canDeliver,
    );
  }

  @override
  Future<void> sendMessage(String recipientJid, ChannelResponse response) async {
    if (response.mediaAttachments.isNotEmpty) {
      _log.warning('Outbound Google Chat media attachments are not yet supported');
    }

    final threadName = response.metadata[threadIdMetadataKey] as String?;
    final sourceId = response.metadata[sourceMessageIdMetadataKey] as String?;
    final nativeQuoteName = _nativeQuotedMessageName(response);
    final nativeQuoteLastUpdateTime = _quotedMessageLastUpdateTime(response, nativeQuoteName);

    // Remove any pending emoji reaction for this turn.
    final pendingReaction = sourceId == null ? null : _pendingReactions.remove(_placeholderKey(recipientJid, sourceId));
    if (pendingReaction != null) {
      await restClient.removeReaction(pendingReaction);
    }

    bool canDeliver() => response.mayDeliver;
    final structuredPayload = response.structuredPayload;
    final fallbackText = outboundFallbackText(response);
    final isFirstChunk = response.metadata[_firstChunkMetadataKey] as bool? ?? true;
    final displayText = isFirstChunk ? _withSenderAttribution(response, fallbackText) : fallbackText;

    if (structuredPayload != null) {
      final sent = await restClient.send(
        spaceName: recipientJid,
        canDeliver: canDeliver,
        threadName: threadName,
        card: structuredPayload,
        quotedMessageName: nativeQuoteName,
        quotedMessageLastUpdateTime: nativeQuoteLastUpdateTime,
      );
      if (sent.messageName != null) {
        final turnId = response.metadata[sourceMessageIdMetadataKey] as String?;
        if (turnId != null) {
          _pendingPlaceholders.remove(_placeholderKey(recipientJid, turnId));
        }
        return;
      }
      _log.warning('Google Chat card send failed for $recipientJid, falling back to plain text');
    }

    if (fallbackText.isEmpty) {
      return;
    }

    final turnId = response.metadata[sourceMessageIdMetadataKey] as String?;
    final placeholder = turnId == null ? null : _pendingPlaceholders.remove(_placeholderKey(recipientJid, turnId));
    if (placeholder != null) {
      if (nativeQuoteName != null) {
        // Can't add quotedMessageMetadata via PATCH — try sending a new
        // quoted message first. If quoting succeeds, delete the placeholder.
        // If quoting fails (403/400), edit the placeholder with the response
        // text instead of deleting it, avoiding the "message deleted by its
        // author" artifact that Google Chat shows for deleted bot messages.
        final sent = await restClient.send(
          spaceName: recipientJid,
          canDeliver: canDeliver,
          threadName: threadName,
          text: fallbackText,
          quotedMessageName: nativeQuoteName,
          quotedMessageLastUpdateTime: nativeQuoteLastUpdateTime,
          fallbackOnQuoteFailure: false,
        );
        if (sent.messageName != null) {
          await restClient.deleteMessage(placeholder);
          return;
        }
        _log.info('Native quote send failed for $recipientJid, editing placeholder instead');
      }
      final updated = await restClient.editMessage(placeholder, displayText, canDeliver: canDeliver);
      if (updated) {
        return;
      }
      _log.warning('Failed to edit typing placeholder for $recipientJid, falling back to new message');
    }

    if (nativeQuoteName != null) {
      await restClient.send(
        spaceName: recipientJid,
        canDeliver: canDeliver,
        threadName: threadName,
        text: fallbackText,
        quotedMessageName: nativeQuoteName,
        quotedMessageLastUpdateTime: nativeQuoteLastUpdateTime,
        textWithoutQuote: displayText,
      );
      return;
    }

    await restClient.send(spaceName: recipientJid, threadName: threadName, text: displayText, canDeliver: canDeliver);
  }

  /// Posts controls into the admitted thread and returns the post identity.
  Future<String?> postPublicationControls({
    required String recipient,
    required String thread,
    required String text,
    required String lookup,
    required List<ThreadPublicationAction> actions,
    required bool Function() canDeliver,
  }) async {
    final sent = await restClient.send(
      spaceName: recipient,
      threadName: thread,
      card: const ChatCardBuilder().publicationCard(text: text, lookup: lookup, actions: actions),
      canDeliver: canDeliver,
    );
    return sent.threadName == thread ? sent.messageName : null;
  }

  /// Associates a pending typing placeholder with an outbound turn id.
  void setPlaceholder({required String spaceName, required String turnId, required String messageName}) {
    _pendingPlaceholders[_placeholderKey(spaceName, turnId)] = messageName;
  }

  /// Returns the pending typing placeholder for [turnId] without removing it.
  String? peekPlaceholderMessageId({required String spaceName, required String turnId}) {
    return _pendingPlaceholders[_placeholderKey(spaceName, turnId)];
  }

  /// Removes the pending typing placeholder for [turnId], if present.
  void clearPlaceholder({required String spaceName, required String turnId}) {
    _pendingPlaceholders.remove(_placeholderKey(spaceName, turnId));
  }

  /// Associates a pending emoji reaction with an outbound turn id.
  void setReaction({required String spaceName, required String turnId, required String reactionName}) {
    _pendingReactions[_placeholderKey(spaceName, turnId)] = reactionName;
  }

  /// Typing indicator placeholder text shown while DartClaw processes a message.
  static const typingMessage = '_DartClaw is typing..._';

  @override
  Future<void> startReplyTyping(String recipientJid, ChannelMessage message) async {
    final turnId = message.id;
    final threadName = message.threadId;
    switch (config.typingIndicatorMode) {
      case TypingIndicatorMode.message:
        if (peekPlaceholderMessageId(spaceName: recipientJid, turnId: turnId) != null) return;
        final placeholder = await restClient.send(spaceName: recipientJid, threadName: threadName, text: typingMessage);
        final placeholderName = placeholder.messageName;
        if (placeholderName != null) {
          setPlaceholder(spaceName: recipientJid, turnId: turnId, messageName: placeholderName);
        }
      case TypingIndicatorMode.emoji:
        if (_pendingReactions.containsKey(_placeholderKey(recipientJid, turnId))) return;
        final target = message.metadata['messageName'] as String? ?? message.id;
        if (target.isNotEmpty) {
          final reactionName = await restClient.addReaction(target, typingIndicatorEmoji);
          if (reactionName != null) {
            setReaction(spaceName: recipientJid, turnId: turnId, reactionName: reactionName);
          }
        }
      case TypingIndicatorMode.disabled:
        break;
    }
  }

  /// Fetches uploaded files after both ingress paths admit and deduplicate the message.
  Future<ChannelMessage> fetchInboundAttachments(ChannelMessage message) async {
    final refs = message.metadata[attachmentMetadataKey];
    final messageName = message.metadata['messageName'];
    if (refs is! List<Object?> || refs.isEmpty || messageName is! String) return message;

    final attachments = [...message.attachments];
    for (final raw in refs.take(5)) {
      final ref = asMap(raw);
      final resource = asMap(ref?['attachmentDataRef'])?['resourceName'];
      if (resource is! String || !resource.startsWith('$messageName/attachments/')) continue;
      final bytes = await restClient.downloadMedia(resource);
      if (bytes == null || bytes.isEmpty) continue;
      attachments.add(
        ChannelAttachment(
          filename: switch (ref?['contentName']) {
            final String name when name.isNotEmpty => name,
            _ => 'attachment',
          },
          mediaType: switch (ref?['contentType']) {
            final String type when type.isNotEmpty => type,
            _ => 'application/octet-stream',
          },
          bytes: bytes,
        ),
      );
    }
    return ChannelMessage(
      id: message.id,
      channelType: message.channelType,
      senderJid: message.senderJid,
      groupJid: message.groupJid,
      text: message.text,
      timestamp: message.timestamp,
      mentionedJids: message.mentionedJids,
      metadata: message.metadata,
      attachments: attachments,
    );
  }

  @override
  bool ownsJid(String jid) => jid.startsWith('spaces/');

  @override
  List<ChannelResponse> formatResponse(String text) {
    final chunks = chunkNativeChatMarkup(markdownToGoogleChat(text.trimLeft()), maxSize: 4000);
    return [
      for (final entry in chunks.asMap().entries)
        ChannelResponse(text: entry.value, metadata: {_firstChunkMetadataKey: entry.key == 0}),
    ];
  }

  @override
  Future<void> disconnect() async {
    _log.info('Disconnecting Google Chat channel');
    await restClient.close();
    _pendingPlaceholders.clear();
    _pendingReactions.clear();
    _log.info('Google Chat channel disconnected');
  }

  String? _nonEmptyString(Object? value) {
    if (value is! String) {
      return null;
    }
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// Prepends `*@Sender* – ` to the response text when quote-reply is
  /// enabled (`sender` or `native`) and the context is a multi-user space.
  ///
  /// Skips DMs (no ambiguity). GROUP_CHAT is included for `sender` mode
  /// (useful in group conversations) but excluded for `native` (API limitation).
  String _withSenderAttribution(ChannelResponse response, String text) {
    if (text.isEmpty) return text;
    if (config.quoteReplyMode == QuoteReplyMode.disabled) return text;
    final spaceType = response.metadata['spaceType'] as String?;
    if (spaceType == 'DM') return text;
    final senderDisplayName = _nonEmptyString(response.metadata['senderDisplayName']);
    if (senderDisplayName == null) return text;
    return '*@$senderDisplayName* – $text';
  }

  /// Returns the message name for native API-level quoting, or null.
  String? _nativeQuotedMessageName(ChannelResponse response) {
    if (config.quoteReplyMode != QuoteReplyMode.native) return null;
    final spaceType = response.metadata['spaceType'] as String?;
    if (spaceType == 'DM' || spaceType == 'GROUP_CHAT') return null;
    final replyToMessageId = response.replyToMessageId;
    if (replyToMessageId != null && messageNamePattern.hasMatch(replyToMessageId)) {
      return replyToMessageId;
    }
    final sourceMessageId = response.metadata[sourceMessageIdMetadataKey] as String?;
    if (sourceMessageId != null && messageNamePattern.hasMatch(sourceMessageId)) {
      return sourceMessageId;
    }
    final messageName = response.metadata['messageName'] as String?;
    if (messageName != null && messageNamePattern.hasMatch(messageName)) {
      return messageName;
    }
    return null;
  }

  String? _quotedMessageLastUpdateTime(ChannelResponse response, String? quotedMessageName) {
    if (quotedMessageName == null) return null;
    final lastUpdateTime = response.metadata['messageCreateTime'] as String?;
    if (lastUpdateTime == null || lastUpdateTime.isEmpty) return null;
    return lastUpdateTime;
  }

  String _placeholderKey(String spaceName, String turnId) => '$spaceName::$turnId';
}
