import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_slack/dartclaw_slack.dart';
import 'package:logging/logging.dart';

import '../conversation/session_findings.dart';
import '../knowledge/source_link_sharing.dart';
import 'channel_publication.dart';

/// Uses the message's authenticated native origin for preparation, source opens and delivery.
final class ChannelSessionSummary {
  const new({
    required this.sessions,
    required this.findings,
    required this.originFor,
    required this.currentScope,
    required this.rateLimiter,
    required this.redactor,
    required this.sourceLinks,
    this.publication,
  });

  final SessionService sessions;
  final SessionFindings findings;
  final RunOrigin Function(ChannelMessage, Channel) originFor;
  final FindChannelScope currentScope;
  final SlidingWindowRateLimiter? rateLimiter;
  final MessageRedactor? redactor;
  final SourceLinkSharing? sourceLinks;
  final ChannelPublication? publication;
  static final _log = Logger('ChannelSessionSummary');

  static bool recognizes(String text) {
    final trimmed = text.trim();
    return trimmed == '/session-summary' ||
        trimmed.startsWith('/session-summary ') ||
        trimmed.startsWith('/session-source ') ||
        trimmed.startsWith('${ChannelPublication.editCommand} ');
  }

  Future<String?> handle(ChannelMessage message, Channel channel) async {
    if (!recognizes(message.text)) return null;
    if (channel.type != ChannelType.slack && channel.type != ChannelType.googlechat) return 'unavailable';
    if (rateLimiter?.check(message.senderJid) == false) return 'unavailable';
    final result = await _deliver(message, channel);
    if (result == 'unavailable') {
      const notice = 'Session summary or original is unavailable.';
      try {
        switch (channel) {
          case SlackChannel():
            await channel.replyPrivately(message, notice);
          case GoogleChatChannel():
            await channel.replyPrivately(message, notice);
        }
      } catch (error) {
        _log.fine('Session summary receipt unavailable (${error.runtimeType})');
      }
    }
    return result;
  }

  Future<String> _deliver(ChannelMessage message, Channel channel) async {
    try {
      final origin = originFor(message, channel);
      final key = origin.chat?.sessionKey;
      final ref = origin.admittingRow;
      final native = origin.chat;
      if (key == null || ref == null || native == null) return 'unavailable';
      final session = await sessions.getByKey(key);
      if (session == null) return 'unavailable';
      final provenance = TurnProvenance.channel(
        channelType: channel.type,
        recipientId: native.recipientId,
        threadId: origin.threadId,
        sessionKey: key,
        senderId: message.senderJid,
        admittingRow: ref,
        requestId: message.id,
      );
      final scope = currentScope(session, provenance);
      final state = await sessions.getConversationState(session.id);
      if (scope == null || state.clearing) return 'unavailable';
      bool stillAllowed() => currentScope(session, provenance) == scope;

      final trimmed = message.text.trim();
      final parts = trimmed.split(RegExp(r'\s+'));
      final prepared = trimmed == '/session-summary'
          ? await findings.prepare(
              session.id,
              provenance: provenance,
              publicationReview: publication?.canOffer(session, channel, provenance) ?? false,
            )
          : null;
      Future<String?> render() async {
        if (trimmed == '/session-summary saved') {
          final notes = await findings.channelNotes(session.id, provenance);
          if (notes.isEmpty) return 'No saved handoff notes in this conversation.';
          return [
            'Saved handoff notes · newest first',
            for (final note in notes) 'Exchanges ${note.first}–${note.last} · /session-summary ${note.id}',
          ].join('\n');
        }
        if (parts.first == '/session-summary') {
          if (prepared == null && (parts.length != 2 || !isValidUuid(parts[1]))) return null;
          final id = prepared == null ? parts[1] : prepared.summary?.id;
          if (id == null) {
            return prepared?.status == FindingsStatus.empty ? 'No completed exchanges to review.' : null;
          }
          final summary = await findings.openSummary(session.id, id, provenance: provenance);
          return summary == null ? null : _render(summary);
        }
        if (parts.length != 3 || !isValidUuid(parts[1]) || !isValidUuid(parts[2])) return null;
        final source = await findings.openSource(session.id, parts[1], parts[2], provenance: provenance);
        if (source == null) return null;
        final excerpt = source.excerpt(SessionFindings.excerptOffset(source));
        final speaker = source.senderDisplayName ?? source.senderId ?? 'Assistant';
        return '$speaker\n${excerpt['text']}';
      }

      return await findings.mutations.run(session.id, () async {
        final current = await sessions.getByKey(key);
        final now = await sessions.getConversationState(session.id);
        if (current?.id != session.id ||
            current?.type != SessionType.channel ||
            now.clearing ||
            now.lifetime != state.lifetime ||
            !stillAllowed()) {
          return 'unavailable';
        }
        final publisher = publication;
        final senderName = message.senderDisplayName ?? message.senderJid;
        if (parts.first == ChannelPublication.editCommand) {
          if (publisher == null) return 'unavailable';
          await publisher.edit(
            session,
            provenance,
            channel,
            senderName,
            trimmed.substring(ChannelPublication.editCommand.length).trim(),
          );
          return 'executed';
        }
        final text = await render();
        if (text == null || !stillAllowed()) return 'unavailable';
        final redacted = redactor?.redact(text) ?? text;
        final filtered = sourceLinks?.filter(redacted, ref) ?? redacted;
        if (prepared?.summary?.id case final summary? when publisher != null) {
          if (await publisher.offer(session, provenance, channel, senderName, summary, filtered)) return 'executed';
        }
        await channel.sendMessage(
          native.recipientId,
          ChannelResponse(
            text: _plainText(
              [
                filtered,
                if (prepared != null && publisher != null) 'Publication is unavailable for this handoff.',
              ].join('\n'),
            ),
            metadata: {threadIdMetadataKey: ?message.threadId},
            canDeliver: stillAllowed,
          ),
        );
        return 'executed';
      });
    } catch (error) {
      _log.fine('Session summary command unavailable (${error.runtimeType})');
      return 'unavailable';
    }
  }

  static String _render(SessionSummary summary) => [
    'Session summary',
    'Original conversation · exchanges ${summary.first}–${summary.last}',
    if (summary.earlier > 0) '${summary.earlier} earlier exchanges supplied as context.',
    if (summary.incomplete) 'Some history or original text was outside the reviewed range.',
    if (summary.findings.isEmpty)
      summary.incomplete ? 'No findings in the reviewed material.' : 'No findings in the reviewed range.',
    for (final (kind: kind, :text, :sources) in summary.findings) ...[
      '${kind.replaceAll('_', ' ')}: $text',
      for (final messageId in sources) '/session-source ${summary.id} $messageId',
    ],
  ].join('\n');

  // Native platforms can interpret <...> as mention or link markup.
  static String _plainText(String value) =>
      value.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
}
