import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart' show ConversationAttachmentManifest, TurnStatus;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show Message;
import 'package:logging/logging.dart';

import 'turn_attachments.dart';
import 'turn_completion.dart';

final _log = Logger('AdmittedExchanges');

typedef AdmittedExchange = ({Message request, Message answer, TurnCompletion completion});

/// Selects originals joined by a recorded successful outcome in this conversation.
List<AdmittedExchange> selectAdmittedExchanges(List<Message> originals, {String? activeRequestId}) {
  final requests = {
    for (final message in originals)
      if (message.role == 'user') message.id: message,
  };
  final exchanges = <AdmittedExchange>[];
  final attempts = <String, int>{};
  final requestCounts = <String, int>{};
  final positions = <int?, int>{};
  var omitted = 0;
  for (final answer in originals) {
    if (answer.role != 'assistant') continue;
    final completion = TurnCompletion.decode(answer.metadata);
    if (completion == null) {
      omitted++;
      continue;
    }
    if (completion.status != TurnStatus.completed || completion.requestId == activeRequestId) continue;
    final request = requests[completion.requestId];
    if (request == null || request.sessionId != answer.sessionId) {
      omitted++;
      continue;
    }
    exchanges.add((request: request, answer: answer, completion: completion));
    attempts.update(completion.turnId, (count) => count + 1, ifAbsent: () => 1);
    requestCounts.update(request.id, (count) => count + 1, ifAbsent: () => 1);
    positions.update(completion.position, (count) => count + 1, ifAbsent: () => 1);
  }
  final candidates = exchanges.length;
  exchanges.removeWhere(
    (exchange) =>
        attempts[exchange.completion.turnId] != 1 ||
        requestCounts[exchange.request.id] != 1 ||
        positions[exchange.completion.position] != 1,
  );
  exchanges.sort((a, b) => (a.completion.position ?? 0).compareTo(b.completion.position ?? 0));
  omitted += candidates - exchanges.length;
  if (omitted > 0) _log.fine('Omitted $omitted assistant originals without an unambiguous admitted completion');
  return exchanges;
}

Map<String, dynamic> admittedUserEntry(Message message, {List<Map<String, dynamic>>? staged, bool channel = false}) {
  final metadata = originalMetadata(message);
  final separated = _frameCoalescedSources(metadata);
  var content = separated ?? message.content;
  if (metadata != null) {
    if (staged != null && metadata['attachments'] is List) metadata['attachments'] = staged;
    content = withRichInputContext(content, metadata);
  }
  final senderId = metadata?['senderId'];
  final displayName = metadata?['senderDisplayName'];
  return {
    'role': 'user',
    'content': content,
    if (separated == null)
      if (senderId is String)
        channelSpeakerKey: ChannelSpeaker(senderId, displayName is String ? displayName : null)
      else if (channel)
        channelSpeakerKey: ChannelSpeaker(null, null),
  };
}

Map<String, dynamic>? originalMetadata(Message message) {
  final json = message.metadata;
  if (json == null) return null;
  try {
    final decoded = jsonDecode(json);
    return decoded is Map<String, dynamic> ? decoded : null;
  } on FormatException {
    return null;
  }
}

String? _frameCoalescedSources(Map<String, dynamic>? metadata) {
  final sources = metadata?['channelSources'];
  if (sources is! List<Object?> || sources.length < 2) return null;
  final parts = <String>[];
  for (final source in sources) {
    if (source case final Map<Object?, Object?> data && {'text': final String text, 'senderId': final String id}) {
      final label = data['senderDisplayName'];
      parts.add(ChannelSpeaker(id, label is String ? label : null).frame(text));
    } else {
      return null;
    }
  }
  return parts.join('\n');
}

List<ConversationAttachmentManifest> originalAttachments(Message request) => [
  if (originalMetadata(request)?['attachments'] case final List<Object?> items)
    for (final item in items.whereType<Map<String, dynamic>>()) ConversationAttachmentManifest.fromJson(item),
];
