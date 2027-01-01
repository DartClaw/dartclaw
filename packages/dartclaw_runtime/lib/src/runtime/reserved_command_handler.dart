import 'dart:async';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide GoogleJwtVerifier, TurnManager, TurnRunner;
import 'package:dartclaw_core/dartclaw_core.dart' as core show TurnManager;
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:logging/logging.dart';

import '../governance/refusal_audit.dart';

enum _ReservedChannelCommand { stop, pause, resume }

_ReservedChannelCommand? _reservedChannelCommand(String text) {
  final lower = text.trim().toLowerCase();
  if (_isCommand(lower, '/stop') || lower == 'stop!') return _ReservedChannelCommand.stop;
  if (_isCommand(lower, '/pause')) return _ReservedChannelCommand.pause;
  if (_isCommand(lower, '/resume')) return _ReservedChannelCommand.resume;
  return null;
}

/// Reports whether [text] is consumed before per-sender rate limiting and pause queueing.
bool isReservedChannelCommand(String text) => _reservedChannelCommand(text) != null;

/// Whether [lower] is exactly [command] or [command] followed by arguments.
///
/// A bare prefix match would admit `/statusreport …` as a reserved command,
/// which skips per-sender rate limiting and pause queueing.
bool _isCommand(String lower, String command) => lower == command || lower.startsWith('$command ');

/// Handles reserved channel commands: `/stop`, `/pause`, `/resume`.
class ReservedCommandHandler {
  static final _log = Logger('ReservedCommandHandler');

  /// Handles reserved commands.
  ///
  /// Returns a non-null string when the command was consumed (handled or
  /// rejected). Returns null when the message is not a recognized reserved command.
  ///
  /// Every reply carries the id of the message it answers and its thread, so a
  /// channel can answer a command in the place it was issued. A non-admin
  /// refusal writes one entry through [auditLogger] before the reply is sent;
  /// a failing write is logged and never withholds the reply.
  static Future<String?> handle(
    ChannelMessage message,
    Channel channel, {
    required GovernanceConfig governance,
    required core.TurnManager Function() turnManagerGetter,
    required TaskService taskService,
    required EventBus eventBus,
    required SseBroadcast sseBroadcast,
    required PauseController pauseController,
    required Future<void> Function(List<PausedChannelTurn>) replayPausedTurns,
    GuardAuditLogger? auditLogger,
  }) async {
    final command = _reservedChannelCommand(message.text);
    if (command == null) return null;

    final senderId = message.senderJid;
    final senderName = message.senderDisplayName ?? senderId;
    final recipientId = resolveRecipientId(message);

    // Admin check — same for all reserved commands.
    if (!governance.isAdmin(senderId)) {
      await auditRefusal(
        auditLogger,
        guard: reservedCommandGuard,
        hook: 'channel_command',
        tool: message.text.trim().split(RegExp(r'\s+')).first.toLowerCase(),
        reason: adminOnlyRefusal,
        channel: message.channelType.name,
        senderId: senderId,
      );
      try {
        await channel.sendMessage(recipientId, _replyTo(message, adminOnlyRefusal));
      } catch (e) {
        _log.warning('Failed to send reserved command rejection to $senderId', e);
      }
      return 'rejected';
    }

    if (command == _ReservedChannelCommand.stop) {
      final stopHandler = EmergencyStopHandler(
        turnManager: turnManagerGetter(),
        taskService: taskService,
        eventBus: eventBus,
        sseBroadcast: sseBroadcast,
      );
      final result = await stopHandler.execute(stoppedBy: senderName);

      final turnCount = result.turnsCancelled;
      final taskCount = result.tasksCancelled;
      final responseText = result.hadActivity
          ? 'All activity stopped by $senderName. '
                '$turnCount turn${turnCount == 1 ? '' : 's'} cancelled, '
                '$taskCount task${taskCount == 1 ? '' : 's'} cancelled.'
          : 'No active tasks or turns to stop.';

      try {
        await channel.sendMessage(recipientId, _replyTo(message, responseText));
      } catch (e) {
        _log.warning('Failed to send stop confirmation to $senderId', e);
      }
      return 'executed';
    }

    if (command == _ReservedChannelCommand.pause) {
      final wasNewlyPaused = pauseController.pause(senderName);
      final responseText = wasNewlyPaused
          ? 'Agent paused by $senderName. Incoming messages will be queued. Send /resume to continue.'
          : 'Agent is already paused by ${pauseController.pausedBy ?? senderName}.';
      try {
        await channel.sendMessage(recipientId, _replyTo(message, responseText));
      } catch (e) {
        _log.warning('Failed to send pause confirmation to $senderId', e);
      }
      return 'executed';
    }

    if (!pauseController.isPaused) {
      try {
        await channel.sendMessage(recipientId, _replyTo(message, 'Agent is not paused.'));
      } catch (e) {
        _log.warning('Failed to send resume response to $senderId', e);
      }
      return 'executed';
    }

    final queueDepth = pauseController.queueDepth;
    final drained = pauseController.drain();
    if (drained != null && drained.isNotEmpty) {
      await replayPausedTurns(drained);
    }

    final sessionCount = drained?.map((entry) => entry.sessionKey).toSet().length ?? 0;
    final responseText = queueDepth == 0
        ? 'Agent resumed by $senderName. No messages were queued.'
        : 'Agent resumed by $senderName. $queueDepth queued message${queueDepth == 1 ? '' : 's'} '
              'from $sessionCount session${sessionCount == 1 ? '' : 's'} submitted for processing.';
    try {
      await channel.sendMessage(recipientId, _replyTo(message, responseText));
    } catch (e) {
      _log.warning('Failed to send resume confirmation to $senderId', e);
    }
    return 'executed';
  }

  static ChannelResponse _replyTo(ChannelMessage message, String text) => ChannelResponse(
    text: text,
    metadata: {sourceMessageIdMetadataKey: message.id, threadIdMetadataKey: ?message.threadId},
  );

  /// Replays paused messages through the channel queue’s ordinary batching.
  static Future<void> drainPauseQueue({required List<PausedChannelTurn> drained, required MessageQueue queue}) async {
    for (final turn in drained) {
      (turn.admission ?? Zone.current).run(() => queue.enqueue(turn.message, turn.channel, turn.sessionKey));
    }
    queue.flushDebounce();
  }
}
