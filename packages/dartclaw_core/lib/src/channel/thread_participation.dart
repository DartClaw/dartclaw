import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'channel.dart';
import 'dm_access.dart';
import 'inbound_gate.dart';

/// The mention rule for channels with threads: a group message must name the bot, except in a thread the bot
/// already takes part in.
///
/// Participation is a bounded in-memory record. A thread it does not hold, such as after a restart, is looked up
/// once and the answer, yes or no, remembered until [note] or an admission overwrites a no.
class ThreadParticipation(Future<bool> Function(String conversationId, String threadId) lookup) {
  static const _maxTrackedThreads = 2000;

  final _lookup = lookup;

  /// Insertion-ordered; the oldest entry goes first.
  final _known = <(String, String), bool>{};
  final _lookups = <(String, String), Future<bool>>{};

  /// [ChannelInboundGate.evaluate] with that exception, recording the thread of an admitted group message.
  ///
  /// Pass [isReply] false for a message known to open its own thread, which saves the lookup. A lookup that throws
  /// is rethrown and asked again next time.
  Future<ChannelInboundDecision> evaluate(
    ChannelMessage message, {
    required DmAccessController? dmAccess,
    required MentionGating? mentionGating,
    required GroupAccessMode groupAccess,
    required List<String> groupAllowlist,
    bool isReply = true,
  }) async {
    final decision = ChannelInboundGate.evaluate(
      message,
      dmAccess: dmAccess,
      mentionGating: mentionGating,
      groupAccess: groupAccess,
      groupAllowlist: groupAllowlist,
    );
    final ChannelMessage(groupJid: conversation, threadId: thread) = message;
    if (conversation == null || thread == null) return decision;
    // The mention is the gate's last stage, so every access rule has already passed.
    if (decision == ChannelInboundDecision.mentionRequired && isReply && await _participates((conversation, thread))) {
      return ChannelInboundDecision.admitted;
    }
    if (decision == ChannelInboundDecision.admitted) note(conversation, thread);
    return decision;
  }

  /// Records that the bot posted in [threadId], so replies there need no mention.
  void note(String conversationId, String threadId) => _remember((conversationId, threadId), true);

  Future<bool> _participates((String, String) key) async =>
      _known[key] ??
      await (_lookups[key] ??= _ask(key).whenComplete(() {
        // Not an arrow: returning the removed future would make it wait for itself.
        _lookups.remove(key);
      }));

  Future<bool> _ask((String, String) key) async {
    final answer = await _lookup(key.$1, key.$2);
    // A post or mention during the lookup is newer than its answer.
    if (_known[key] case final noted?) return noted;
    _remember(key, answer);
    return answer;
  }

  void _remember((String, String) key, bool participates) {
    _known
      ..remove(key)
      ..[key] = participates;
    if (_known.length > _maxTrackedThreads) _known.remove(_known.keys.first);
  }
}
