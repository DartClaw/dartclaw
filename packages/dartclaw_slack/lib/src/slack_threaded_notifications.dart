import 'package:dartclaw_core/dartclaw_core.dart'
    show ChannelClaims, ChannelNotification, ChannelResponse, ThreadedNotifications, ThreadedPost, threadIdMetadataKey;
import 'package:logging/logging.dart';

import 'slack_markdown.dart';
import 'slack_run_approval.dart';
import 'slack_web_api_client.dart';

/// Slack's limit for the text of one `section` block.
const _maxSectionTextLength = 3000;

final _partialEntity = RegExp(r'&[a-z]{0,3}$');

/// Slack's [ThreadedNotifications]: a thread is a conversation and the `ts` of
/// its first message, and notifications render as Block Kit sections.
///
/// The identity is `'<conversationId>:<thread_ts>'`; Slack channel ids and
/// timestamps contain no `:`, so [slackThreadIdentity] and [_split] are exact inverses.
class SlackThreadedNotifications implements ThreadedNotifications {
  static final _log = Logger('SlackThreadedNotifications');

  final SlackWebApiClient _api;
  final void Function(String conversation, String threadTs) _noteParticipation;

  /// Creates the capability over [api]; every post it makes is reported to
  /// [noteParticipation], so a reply in that thread needs no mention.
  const new({
    required SlackWebApiClient api,
    required void Function(String conversation, String threadTs) noteParticipation,
  }) : _api = api,
       _noteParticipation = noteParticipation;

  @override
  String? extractThread(Map<String, dynamic> metadata) {
    final conversation = metadata['spaceName'];
    final threadTs = metadata[threadIdMetadataKey];
    if (conversation is! String || conversation.isEmpty || threadTs is! String || threadTs.isEmpty) return null;
    return slackThreadIdentity(conversation, threadTs);
  }

  @override
  ChannelResponse render(ChannelNotification notification) {
    final status = notification.status.replaceAll('_', ' ');
    final body = notification.body?.trim();
    final error = notification.error?.trim();
    final facts = [
      for (final entry in notification.facts.entries)
        '*${escapeSlackMarkdown(entry.key)}*: ${escapeSlackMarkdown(entry.value)}',
    ];
    final sections = [
      '*${escapeSlackMarkdown(notification.title)}* – ${escapeSlackMarkdown(status)}',
      if (body != null && body.isNotEmpty) escapeSlackMarkdown(body),
      if (error != null && error.isNotEmpty) '*Error*: ${escapeSlackMarkdown(error)}',
      if (facts.isNotEmpty) facts.join('\n'),
    ];
    return ChannelResponse(
      text: escapeSlackMarkdown(notification.text),
      structuredPayload: {
        'blocks': [
          for (final text in sections)
            {
              'type': 'section',
              'text': {'type': 'mrkdwn', 'text': _clip(text)},
            },
          if (notification.actions.isNotEmpty)
            {
              'type': 'actions',
              'elements': [
                for (final action in notification.actions)
                  {
                    'type': 'button',
                    'text': {'type': 'plain_text', 'text': action.label},
                    'action_id': action.id,
                    'value': encodeRunActionValue(notification.actionData),
                  },
              ],
            },
        ],
      },
    );
  }

  @override
  Future<ThreadedPost?> sendToNewThread(
    String recipientId,
    ChannelResponse response, {
    required String threadKey,
  }) async {
    final ts = await _post(recipientId, response, threadTs: null);
    return ts == null ? null : ThreadedPost(threadId: slackThreadIdentity(recipientId, ts), messageId: ts);
  }

  @override
  Future<ThreadedPost?> sendToThread(String recipientId, ChannelResponse response, {required String threadId}) async {
    final route = _split(threadId);
    if (route == null || route.conversation != recipientId) {
      _log.warning('Not a Slack thread identity: $threadId');
      return null;
    }
    final ts = await _post(recipientId, response, threadTs: route.threadTs);
    return ts == null ? null : ThreadedPost(threadId: threadId, messageId: ts);
  }

  @override
  Future<bool> edit(String recipientId, String messageId, ChannelResponse response) async {
    try {
      // Slack keeps a message's old blocks unless the update names new ones, so a response without blocks clears them.
      await _api.updateMessage(
        channel: recipientId,
        ts: messageId,
        text: response.text,
        blocks: _blocksOf(response) ?? const [],
        canDeliver: () => response.mayDeliver,
      );
      return true;
    } on SlackApiException catch (error) {
      _log.warning('Could not edit Slack message $messageId in $recipientId (${error.runtimeType})');
      return false;
    }
  }

  static List<Map<String, dynamic>>? _blocksOf(ChannelResponse response) {
    final rawBlocks = response.structuredPayload?['blocks'];
    return rawBlocks is List
        ? [
            for (final block in rawBlocks)
              if (block is Map) Map<String, dynamic>.from(block),
          ]
        : null;
  }

  Future<String?> _post(String recipientId, ChannelResponse response, {required String? threadTs}) async {
    final blocks = _blocksOf(response);
    try {
      final ts = await _api.postMessage(
        channel: recipientId,
        text: response.text,
        threadTs: threadTs,
        blocks: blocks,
        canDeliver: () => response.mayDeliver,
      );
      if (ts == null) {
        _log.warning('Slack reported no timestamp for a notification posted to $recipientId');
        return null;
      }
      _noteParticipation(recipientId, threadTs ?? ts);
      return ts;
    } on SlackApiException catch (error) {
      if (error.statusCode == 200 && error.errorCode != null) ChannelClaims.rejected();
      _log.warning('Could not post a Slack notification to $recipientId (${error.runtimeType})');
      return null;
    }
  }

  static ({String conversation, String threadTs})? _split(String threadId) {
    final separator = threadId.indexOf(':');
    if (separator <= 0 || separator == threadId.length - 1) return null;
    return (conversation: threadId.substring(0, separator), threadTs: threadId.substring(separator + 1));
  }

  /// Truncates to Slack's section limit without leaving half an entity behind.
  static String _clip(String text) {
    if (text.length <= _maxSectionTextLength) return text;
    return '${text.substring(0, _maxSectionTextLength - 3).replaceFirst(_partialEntity, '')}...';
  }
}

/// Canonical Slack thread identity for one conversation and one root timestamp.
String slackThreadIdentity(String recipientId, String threadTs) => '$recipientId:$threadTs';
