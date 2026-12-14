import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'channel.dart';
import 'channel_task_bridge_support.dart';

/// Callback for handling commands consumed before rate limiting.
///
/// Returns a non-null response key when the command was handled (consumed).
/// Returns null when the message is not a recognized reserved command.
/// The handler is responsible for sending any response to the channel.
typedef ReservedCommandDispatch = Future<String?> Function(ChannelMessage message, Channel channel);

/// Handles reserved commands and rate limits before ordinary channel turns.
///
/// Extracted from [ChannelManager] to separate task workflow concerns from
/// channel lifecycle and message routing.
///
/// It is a stateless coordinator — all state lives in the injected services.
class ChannelTaskBridge {
  final ReservedCommandDispatch? _reservedCommandHandler;
  final bool Function(String text)? _isReservedCommand;
  late final ChannelTaskBridgeSupport _support;

  new({
    ReservedCommandDispatch? reservedCommandHandler,
    SlidingWindowRateLimiter? perSenderRateLimiter,
    bool Function(String senderId)? isAdmin,
    bool Function(String text)? isReservedCommand,
  }) : _reservedCommandHandler = reservedCommandHandler,
       _isReservedCommand = isReservedCommand {
    _support = ChannelTaskBridgeSupport(
      perSenderRateLimiter: perSenderRateLimiter,
      isAdmin: isAdmin,
      isReservedCommand: isReservedCommand,
    );
  }

  /// Returns `true` when [text] is recognized as a reserved command.
  ///
  /// Used by [ChannelManager] to let reserved commands bypass pause handling
  /// while still queueing all other inbound traffic during a pause window.
  bool isReservedCommand(String text) => _isReservedCommand?.call(text) ?? false;

  /// Returns whether a reserved command or a rate-limit refusal consumed [message].
  Future<bool> tryHandle(ChannelMessage message, Channel channel) async {
    final reservedHandler = _reservedCommandHandler;
    if (reservedHandler != null) {
      final response = await reservedHandler(message, channel);
      if (response != null) {
        return true; // consumed
      }
    }

    return _support.tryRejectRateLimited(message, channel);
  }
}
