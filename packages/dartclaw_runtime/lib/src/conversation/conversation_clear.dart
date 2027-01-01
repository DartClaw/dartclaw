import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show ConversationRetention;
import 'package:path/path.dart' as p;

/// The caller holds the session mutation boundary. Persist retirement before
/// removing files so a restarted reader can finish the same clear.
Future<ConversationState> clearConversation({
  required SessionService sessions,
  required MessageService messages,
  required String sessionId,
  required DateTime now,
  void Function(String)? clearProcessAttachments,
}) async {
  final before = await sessions.getConversationState(sessionId);
  if (messages.conversations != null && await sessions.retentionFor(sessionId) == ConversationRetention.durable) {
    final retired = await sessions.clearCurrentLifetime(sessionId, before, now);
    messages.publishClear(sessionId);
    return retired;
  }
  final pending = before.beginClear(now);
  if (!identical(before, pending)) await sessions.updateConversationState(sessionId, pending);
  await messages.clearMessages(sessionId);
  clearProcessAttachments?.call(sessionId);
  for (final directory in [
    Directory(p.join(sessions.baseDir, sessionId, 'conversation')),
    Directory(p.join(messages.baseDir, sessionId, 'attachments')),
  ]) {
    if (await directory.exists()) await directory.delete(recursive: true);
  }
  final cleared = pending.finishClear();
  await sessions.updateConversationState(sessionId, cleared);
  return cleared;
}
