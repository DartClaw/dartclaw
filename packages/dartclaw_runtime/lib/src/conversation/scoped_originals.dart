import 'dart:convert';
import 'dart:math' show max, min;

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:uuid/uuid.dart';

import 'admitted_exchanges.dart';
import 'turn_completion.dart';

/// One original in an admitted exchange, including each member of a coalesced request.
final class ScopedOriginal(
  final Message parent,
  final String id,
  final String text,
  final String? senderId,
  final String? senderDisplayName,
  final int position,
) {
  static const maxExcerptChars = 4000;

  /// Recovery and the search index cite the complete persisted request.
  ScopedOriginal get whole {
    if (id == parent.id) return this;
    final label = originalMetadata(parent)?['senderDisplayName'];
    return ScopedOriginal(parent, parent.id, parent.content, senderId, label is String ? label : null, position);
  }

  String get version => sha256
      .convert(utf8.encode(jsonEncode([parent.toJson(), id, text, senderId, senderDisplayName, position])))
      .toString();

  Map<String, Object?> excerpt(int offset) {
    final start = _codePointBoundary(text, offset.clamp(0, text.length));
    final end = _codePointBoundary(text, (start + maxExcerptChars).clamp(0, text.length));
    return {
      'session_id': parent.sessionId,
      'message_id': id,
      'role': parent.role,
      'created_at': parent.createdAt.toUtc().toIso8601String(),
      'sender_id': senderId,
      'sender_display_name': senderDisplayName,
      'text': text.substring(start, end),
      'truncated': start > 0 || end < text.length,
      'offset': start,
      'next_offset': ?(end < text.length ? end : null),
    };
  }
}

int _codePointBoundary(String text, int offset) =>
    offset > 0 && offset < text.length && (text.codeUnitAt(offset) & 0xFC00) == 0xDC00 ? offset - 1 : offset;

const _findingsPrefixLimit = 512;
const findingsNewExchangeLimit = 12;
const findingsEarlierExchangeLimit = 4;
const findingsTranscriptScanBytes = 8 * 1024 * 1024;

typedef ScopedExchange = ({int position, List<ScopedOriginal> originals});
typedef ScopedOriginals = ({List<ScopedExchange> exchanges, bool completeBefore, bool completeAfter});

/// Selects bounded eligible originals in completion order for one already resolved grant.
Future<ScopedOriginals> readScopedOriginals(
  MessageService messages,
  String sessionId,
  ConversationState state,
  String? channelScope,
) async {
  final window = await messages.getMessagesPrefix(sessionId, count: _findingsPrefixLimit + 1);
  final prefix = window.take(_findingsPrefixLimit).where((message) => state.includesMessage(message.id));
  return (
    exchanges: _scopedExchanges(prefix.toList(), channelScope),
    completeBefore: true,
    completeAfter: window.length <= _findingsPrefixLimit,
  );
}

/// Explicit lookup can also reopen recent originals beyond the summary prefix.
Future<({List<ScopedExchange> exchanges, bool complete})> readLookupOriginals(
  MessageService messages,
  String sessionId,
  ConversationState state,
  String? channelScope,
) async {
  final window = await messages.getLookupOriginals(sessionId);
  final visible = window.head.followedBy(window.tail).where((message) => state.includesMessage(message.id));
  return (exchanges: _scopedExchanges(visible.toList(), channelScope), complete: window.complete);
}

// Positions belong to terminal answers. Requests can precede this window when
// a queued attempt completes after newer messages were admitted.
Future<ScopedOriginals> readScopedCompletionRange(
  MessageService messages,
  String sessionId,
  ConversationState state,
  String? channelScope, {
  required int after,
  int? through,
  bool recent = false,
  bool Function()? stillReading,
}) async {
  if (messages.conversations case final store?) {
    if (stillReading?.call() == false) throw StateError('Completion scan stopped');
    final count = recent ? findingsNewExchangeLimit + findingsEarlierExchangeLimit : findingsNewExchangeLimit + 1;
    final selected = await store.completedOriginals(
      sessionId,
      state.lifetime,
      channelScope ?? 'personal',
      after: after,
      through: through,
      recent: recent,
      count: count + 1,
      context: findingsEarlierExchangeLimit + 1,
    );
    final exchanges = _scopedExchanges(
      selected.where((message) => state.includesMessage(message.id)).toList(),
      channelScope,
    );
    final offset = exchanges.indexWhere((exchange) => exchange.position > after);
    final start = offset < 0 ? exchanges.length : offset;
    final first = max(0, recent ? exchanges.length - count : start - findingsEarlierExchangeLimit);
    final last = recent ? exchanges.length : min(exchanges.length, start + count);
    return (
      exchanges: exchanges.sublist(first, last),
      completeBefore: first == 0,
      completeAfter: last == exchanges.length,
    );
  }
  final fresh = <Message>[];
  final earlier = <Message>[];
  var completeBefore = true;
  var completeAfter = true;
  await for (final message in messages.scanMessages(sessionId, maxBytes: findingsTranscriptScanBytes)) {
    if (stillReading?.call() == false) throw StateError('Completion scan stopped');
    if (message.role != 'assistant' || !state.includesMessage(message.id)) continue;
    final completion = TurnCompletion.decode(message.metadata);
    final position = completion?.position;
    if (position == null || completion!.channelReplayScope != channelScope || completion.workflowGrant != null) {
      continue;
    }
    if (through != null && position > through) {
      completeAfter = false;
      break;
    }
    if (position <= after) {
      if (earlier.length == findingsEarlierExchangeLimit) {
        completeBefore = false;
        earlier.removeAt(0);
      }
      earlier.add(message);
      continue;
    }
    if (fresh.length ==
        (recent ? findingsNewExchangeLimit + findingsEarlierExchangeLimit : findingsNewExchangeLimit + 1)) {
      if (!recent) {
        completeAfter = false;
        break;
      }
      completeBefore = false;
      fresh.removeAt(0);
    }
    fresh.add(message);
  }

  final selected = [...earlier, ...fresh];
  final requestIds = selected.map((answer) => TurnCompletion.decode(answer.metadata)!.requestId).toSet();
  if (requestIds.isNotEmpty) {
    await for (final message in messages.scanMessages(sessionId, maxBytes: findingsTranscriptScanBytes)) {
      if (stillReading?.call() == false) throw StateError('Completion scan stopped');
      if (message.role == 'user' && state.includesMessage(message.id) && requestIds.remove(message.id)) {
        selected.add(message);
      }
      if (requestIds.isEmpty) break;
    }
  }
  return (
    exchanges: _scopedExchanges(selected, channelScope),
    completeBefore: completeBefore,
    completeAfter: completeAfter,
  );
}

List<ScopedExchange> _scopedExchanges(List<Message> originals, String? channelScope) {
  final exchanges = <ScopedExchange>[];
  for (final exchange in selectAdmittedExchanges(originals)) {
    final completion = exchange.completion;
    final position = completion.position;
    if (completion.channelReplayScope != channelScope || completion.workflowGrant != null || position == null) {
      continue;
    }
    final request = exchange.request;
    final metadata = originalMetadata(request);
    final senderId = metadata?['senderId'];
    if (channelScope != null && (senderId is! String || senderId.isEmpty)) continue;
    final originals = <ScopedOriginal>[];
    if (metadata?['channelSources'] case final List<Object?> parts when parts.length > 1) {
      final ids = <String>{};
      for (final part in parts) {
        if (part case {'id': final String nativeId, 'text': final String text, 'senderId': final String partSender}
            when nativeId.isNotEmpty && partSender == senderId && ids.add(nativeId)) {
          final label = part['senderDisplayName'];
          originals.add(
            ScopedOriginal(
              request,
              const Uuid().v5(Namespace.url.value, '${request.id}/${Uri.encodeComponent(nativeId)}'),
              text,
              partSender,
              label is String ? label : null,
              position,
            ),
          );
        }
      }
      if (originals.length != parts.length) continue;
    } else {
      final label = metadata?['senderDisplayName'];
      originals.add(
        ScopedOriginal(
          request,
          request.id,
          request.content,
          senderId is String ? senderId : null,
          label is String ? label : null,
          position,
        ),
      );
    }
    final answer = exchange.answer;
    originals.add(ScopedOriginal(answer, answer.id, answer.content, null, null, position));
    exchanges.add((position: position, originals: originals));
  }
  return exchanges;
}
