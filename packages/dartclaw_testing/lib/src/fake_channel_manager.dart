import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';

/// Capturing [ChannelManager] fake that records inbound messages.
///
/// Wraps a single-turn [MessageQueue] with a no-op dispatcher so channel tests
/// can assert which [ChannelMessage]s reached the manager via
/// [handleInboundMessage] without driving real turn execution.
class FakeChannelManager extends ChannelManager {
  /// Inbound messages captured in arrival order.
  final List<ChannelMessage> received = [];

  new()
    : super(
        queue: MessageQueue(
          dispatcher: (
            _,
            _, {
            required channelType,
            senderJid,
            senderDisplayName,
            groupJid,
            recipientId,
            threadId,
            attachments = const [],
            originals = const [],
          }) async => '',
          maxConcurrentTurns: 1,
        ),
        config: const ChannelConfig.defaults(),
      );

  @override
  void handleInboundMessage(ChannelMessage message) {
    received.add(message);
  }
}
