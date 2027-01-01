/// Shared utilities for Google Chat message parsing and filtering.
library;

import 'package:dartclaw_core/dartclaw_core.dart' show ChannelResponse;

import 'google_chat_rest_client.dart' show isThreadInSpace;

/// The plain text delivered for [response] when its card is absent or refused.
///
/// A card with no producer text falls to a generic line, never to a paraphrase
/// of the card.
String outboundFallbackText(ChannelResponse response) {
  if (response.text.isNotEmpty) {
    return response.text;
  }
  return response.structuredPayload == null ? '' : 'DartClaw sent an update.';
}

/// Safely casts a value to `Map<String, dynamic>`, or returns `null`.
///
/// Handles both `Map<String, dynamic>` (direct match) and generic `Map`
/// (re-keyed via string conversion).
Map<String, dynamic>? asMap(Object? value) {
  if (value is Map<String, dynamic>) return value;
  if (value is Map) return value.map((key, value) => MapEntry('$key', value));
  return null;
}

/// Returns `true` if the [sender] map represents a bot user.
///
/// Matches when `sender['type'] == 'BOT'` or when [sender]'s `name` field
/// equals the configured [botUser] resource name.
bool isBotMessage(Map<String, dynamic>? sender, {String? botUser}) {
  if (sender == null) return false;
  if (sender['type'] == 'BOT') return true;
  return botUser != null && botUser.isNotEmpty && sender['name'] == botUser;
}

/// Resolves the user-facing text from a Google Chat message resource.
///
/// Prefers `argumentText` (which strips the @mention prefix) over `text`.
/// Returns `null` if both are empty.
String? resolveMessageText(Map<String, dynamic> message) {
  final argumentText = (message['argumentText'] as String?)?.trim();
  if (argumentText != null && argumentText.isNotEmpty) return argumentText;
  final text = (message['text'] as String?)?.trim();
  if (text != null && text.isNotEmpty) return text;
  return null;
}

/// The user resource names a Google Chat message mentions, from its annotations.
List<String> resolveMentionedUsers(Map<String, dynamic> message) => [
  if (message['annotations'] case final List<Object?> annotations)
    for (final annotation in annotations)
      if (asMap(annotation) case {'type': 'USER_MENTION', 'userMention': final Object? mention})
        if (asMap(asMap(mention)?['user'])?['name'] case final String name when name.isNotEmpty) name,
];

/// Resolves the normalized space type from a Google Chat `space` resource.
///
/// A legacy `ROOM` can be a named space or a group chat. Preserve the more
/// specific kind when supplied. Conflicting kinds keep the legacy precedence.
/// `DIRECT_MESSAGE` normalizes to `DM`, so one spelling
/// reaches every consumer of the result.
///
/// Returns [fallback] when the resource carries neither key, or carries a
/// non-string value for both. The default fails closed: a message that cannot
/// be proven to come from a named space is access-checked as a direct message
/// rather than admitted under the group policy. Pass a different [fallback]
/// only where the event source itself proves the space kind.
String resolveSpaceType(Map<String, dynamic>? space, {String fallback = 'DM'}) {
  final raw = switch (space) {
    {'type': 'ROOM', 'spaceType': 'SPACE'} => 'SPACE',
    {'type': 'ROOM', 'spaceType': 'GROUP_CHAT'} => 'GROUP_CHAT',
    {'type': final String type} => type,
    {'spaceType': final String spaceType} => spaceType,
    _ => fallback,
  };
  return raw == 'DIRECT_MESSAGE' ? 'DM' : raw;
}

/// Resolves the group JID from a Google Chat space type and name.
///
/// Returns `null` for a direct message under either spelling (no group
/// context). Returns the space name for `ROOM`, `SPACE`, and unknown types.
String? resolveGroupJid({required String spaceType, required String spaceName}) {
  return switch (spaceType) {
    'DM' || 'DIRECT_MESSAGE' => null,
    _ => spaceName,
  };
}

/// Resolves the existing native thread required by a Chat message. An empty
/// thread on a message that requires one must be refused at ingress.
({bool required, String? id}) resolveMessageThread(
  Map<String, dynamic>? space,
  Map<String, dynamic> message, {
  required String spaceType,
  required String spaceName,
  bool requireKnownSpaceThreading = false,
  Object? eventThread,
}) {
  final threadingState = space?['spaceThreadingState'];
  final required =
      space?['sessionState'] == 'THREAD' ||
      (spaceType != 'DM' &&
          threadingState != 'UNTHREADED_MESSAGES' &&
          (threadingState == 'THREADED_MESSAGES' ||
              threadingState == 'GROUPED_MESSAGES' ||
              (requireKnownSpaceThreading && spaceType == 'SPACE') ||
              space?['threaded'] == true ||
              message['threadReply'] == true ||
              eventThread != null ||
              message['thread'] != null));
  if (!required) return (required: false, id: null);

  // Commands and dialogs can report the thread on the event without a message.
  final name = asMap(message['thread'] ?? eventThread)?['name'];
  final consistent = eventThread == null || asMap(eventThread)?['name'] == name;
  final id = consistent && name is String && isThreadInSpace(name, spaceName) ? name : null;
  return (required: true, id: id);
}

/// Transports carry uploaded attachment references until admission permits fetching them.
const attachmentMetadataKey = 'googleChatAttachments';
