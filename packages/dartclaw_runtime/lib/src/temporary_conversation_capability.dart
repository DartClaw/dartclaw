import 'package:dartclaw_kernel/dartclaw_kernel.dart';

/// Effective executable row used to offer a temporary conversation.
final class TemporaryConversationCapability {
  const new({required this.providerId, required this.policy, required this.available, required this.reason});

  final String providerId;
  final ExecutionPolicy policy;
  final bool available;
  final String reason;

  /// Why [capability] offers no temporary conversation, or `null` when it does.
  ///
  /// The one text the menu shows and the create route answers with.
  static String? refusalFor(TemporaryConversationCapability? capability) => switch (capability) {
    TemporaryConversationCapability(available: true) => null,
    TemporaryConversationCapability(reason: final reason) when reason.isNotEmpty => reason,
    _ => 'Temporary conversations are unavailable on this host',
  };
}
