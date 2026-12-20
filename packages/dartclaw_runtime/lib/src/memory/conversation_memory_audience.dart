import 'package:dartclaw_core/dartclaw_core.dart' show TurnProvenance;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show Session, SessionKey, SessionType;

/// Private corpus access in each conversation audience, independent of Reader and workspace binding.
enum ConversationMemoryAudience {
  personal,
  temporary,
  channel,
  unresolved;

  static ConversationMemoryAudience resolve(Session? session, TurnProvenance? turn) {
    // A row authorizes shared knowledge, and a workspace supplies a principal. Neither binds that
    // corpus to a channel audience, including a DM and a per-member conversation in a shared space.
    if (turn?.channelType != null || session?.originType == SessionType.channel) return channel;
    if (session == null) return unresolved;
    final key = session.channelKey;
    if (session.type == SessionType.archive && key != null && key != 'main') {
      try {
        final scope = SessionKey.parse(key).scope;
        if (scope == 'dm' || scope == 'group') return channel;
      } on FormatException {
        return channel;
      }
    }
    return session.retention.isDurable ? personal : temporary;
  }

  /// Conversation evidence can stay at its source if the session has a durable lifetime.
  static bool canRetainSource(Session? session) => session?.retention.isDurable == true;

  bool get canReadPrivateCorpus => this == personal || this == temporary;
  bool get canWritePrivateCorpus => this == personal;
}
